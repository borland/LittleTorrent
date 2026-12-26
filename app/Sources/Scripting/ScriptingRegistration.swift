// LittleTorrent — app layer: Apple-event registration (piece 4c, step 4).
//
// Why this file exists (breakdown-4 4c): the 4b handler object is an
// NSObject — NSAppleEventManager messages handlers through the ObjC runtime
// and the SwiftUI App struct is not messageable — but it needs a live
// TorrentListViewModel, which only exists after the composition root's
// async bootstrap (AppSessionHolder.bootstrap). Registration and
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
//
// The file also carries the dispatch heal (improvement req 3): the wrapper
// that keeps the registration above ALIVE across Apple events the manager
// dispatches without a registered handler. See the
// `ScriptingAEDispatchHeal` section below for the defect, the mechanism,
// and the evidence.
//
// The same delegate method installs the standard-suite handlers
// (improvement req 4) — core/'cnte' (count windows) and core/'clos'
// (close window N) — which live in ScriptingStandardAEHandler.swift with
// their own wire-format and semantics documentation.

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

// MARK: - Dispatch heal (improvement req 3: fall-through AE poisoning)

/// Keeps the suite's registration alive across Apple events that
/// `NSAppleEventManager` dispatches WITHOUT a registered handler.
///
/// THE DEFECT (improvements.md req 3, reproduced deterministically on
/// macOS 27.3 / 26C62): sending any standard-suite command the app does
/// not register a handler for — `close window 1` (core/'clos'),
/// `count windows` (core/'cnte'), `get URL` (GURL/'gurl'), or a
/// LaunchServices aevt (aevt/'rapp' reopen, delivered by `open -a` on a
/// running app) — PERMANENTLY degrades the custom surface: every later
/// 'LTor' command stops reaching the registered forwarder (the handler is
/// never invoked) and the sender gets an immediate empty reply, which
/// AppleScript renders as `missing value`. The app itself stays healthy —
/// natively-handled events (aevt/'quit') keep working — and only a process
/// restart restored the surface before this fix.
///
/// (Req 4 review correction, dispatch-breakpoint verified: an earlier
/// revision of this comment listed `activate` (aevt/'acrt') among the
/// fall-throughs; `activate` sends NO Apple event at all in any app state
/// — frontmost, background, zero-window — so it cannot fall through. The
/// aevt-family events that genuinely arrive are LaunchServices' own,
/// e.g. 'rapp'. The heal covers every unregistered dispatch identically
/// either way.)
///
/// THE MECHANISM (established empirically; the corrupted state is private
/// to the framework and not observable from app code — `NSAppleEventManager`
/// exposes no inspection API):
///  - The fall-through path is Cocoa's built-in scriptability fallback. The
///    SDK header frames exactly this split: apps that register handlers get
///    them messaged; everything else goes through the built-in, sdef-driven
///    script-command machinery. The sdef declares no standard suite, so
///    every standard command the sender uses arrives unregistered.
///  - The fallback's handling leaves the manager's dispatch state such that
///    subsequent events WITH registered handlers are no longer dispatched to
///    them. Evidence the fallback is the trigger: registering a handler for
///    the very (class, id) that would otherwise fall through prevents the
///    degradation entirely (a sentinel handler on core/'clos' handled the
///    event and the surface stayed healthy afterwards).
///  - Evidence that re-asserting the registration resets the state: ANY
///    subsequent `setEventHandler` call restores dispatch — a periodic
///    re-registration healed a poisoned surface within one period, and the
///    dispatch-level re-assertion below heals it synchronously.
///
/// THE FIX: wrap the manager's per-event dispatch entry point —
/// `dispatchRawAppleEvent:withRawReply:handlerRefCon:`, the documented
/// method every received Apple event passes through (the delivery stack is
/// `AEProcessAppleEvent` → `aeProcessAppleEvent` →
/// `_NSAppleEventManagerGenericHandler` → this method) — so that after each
/// dispatch COMPLETES, the suite's registration is re-asserted. The
/// re-assertion is idempotent (the SDK documents that `setEventHandler`
/// replaces an existing registration for the same class/id), runs on the
/// main thread (AE dispatch is main-thread, A4), and touches nothing but
/// the event manager's table — the forwarder's lock-guarded handler slot is
/// not involved. In the healthy case it replaces the eight entries with
/// identical ones (a no-op); after a fall-through dispatch it restores
/// handler dispatch synchronously, before the next event can arrive.
///
/// The fall-through event itself is dispatched EXACTLY as before — the
/// built-in machinery still answers unsupported standard commands with
/// their usual errors (verified: -1708 for core/'clos' and core/'cnte',
/// -1728 for GURL/'gurl' after the fix) — so no standard-suite behavior is
/// added or changed; only the registration's survival is.
///
/// WHY NOT THE ALTERNATIVES: sentinel handlers for every standard (class,
/// id) pair cannot enumerate the open-ended set of events a sender might
/// use (and a sentinel that answers on the app's behalf would fabricate a
/// reply for commands the app does not implement); a periodic
/// re-registration timer leaves a race window between a fall-through
/// dispatch and the next tick. The dispatch-level re-assertion is
/// event-driven and synchronous — the reset logic done at the right moment.
///
/// Threading: install runs once on the main thread at launch (the app
/// delegate); dispatch and the re-assertion run on the main thread (A4).
/// The statics below are therefore main-thread-only; no locking machinery
/// is built for them (same discipline as the file's re-entrancy notes —
/// D3 tolerates re-entrant delivery, and the re-assertion is idempotent).
final class ScriptingAEDispatchHeal: NSObject {

    /// The original dispatch implementation, captured at install time.
    /// The wrapper calls it THROUGH this IMP: calling the same selector on
    /// self would re-enter the wrapper — the receiver is the
    /// `NSAppleEventManager` instance, whose method slot now holds the
    /// wrapper — i.e. infinite recursion (observed: 87,104 levels deep,
    /// stack exhaustion; crash report
    /// LittleTorrent-2026-12-26-090425.ips). Internal for the test seam
    /// (D6): the unit tests install a recording fake.
    static var capturedOriginalIMP: IMP?

    /// What runs after each dispatch completes: re-assert the suite
    /// registration. Internal for the test seam (D6): the unit tests swap
    /// in a recorder and assert the call AND its position (after the
    /// dispatch, never before).
    static var healAction: () -> Void = {
        ScriptingAEForwarder.shared.registerWithAppleEventManager()
    }

    /// Guards against a double install: `method_exchangeImplementations`
    /// called a second time would swap the wrapper back out (uninstalling
    /// the heal). The app delegate fires once per process; the guard makes
    /// the once-ness explicit rather than relying on the call site.
    private static var installed = false

    /// Installs the heal — once, on the GUI path only (the app delegate
    /// guards the LT_SELFTEST environment; the selftest path never
    /// registers AEs at all). Both `class_getInstanceMethod` lookups are
    /// unreachable-on-supported-OS guards: the dispatch method is declared
    /// in the public SDK header and the wrapper method exists by
    /// construction. On the (impossible) lookup failure the app runs with
    /// the pre-fix behavior rather than crashing — diagnose, never
    /// fabricate.
    static func installDispatchHeal() {
        guard !installed else { return }
        let dispatchSelector =
            NSSelectorFromString("dispatchRawAppleEvent:withRawReply:handlerRefCon:")
        guard let original = class_getInstanceMethod(NSAppleEventManager.self,
                                                     dispatchSelector),
              let heal = class_getInstanceMethod(
                  ScriptingAEDispatchHeal.self,
                  #selector(ScriptingAEDispatchHeal.dispatchRawAppleEvent(
                    _:withRawReply:handlerRefCon:))) else {
            return
        }
        // Capture BEFORE the exchange: after it, the original method's slot
        // holds the wrapper, and `method_getImplementation` would hand back
        // the wrapper (self-recursion through the cast IMP).
        capturedOriginalIMP = method_getImplementation(original)
        method_exchangeImplementations(original, heal)
        installed = true
    }

    /// The wrapped dispatch implementation — the A1-style entry point the
    /// ObjC runtime messages for EVERY received Apple event (the receiver
    /// is the shared `NSAppleEventManager` instance, NOT this class: the
    /// method body must therefore use only the statics above, never
    /// instance state).
    ///
    /// Contract (pinned by ScriptingAEDispatchHealTests): call the captured
    /// original with the receiver, selector, and arguments exactly as
    /// received; return its result unchanged; run the heal action
    /// afterwards. The pointer/scalar signature mirrors the SDK declaration
    /// (`const AppleEvent *`, `AppleEvent *`, `SRefCon` — `void *` on 64-bit,
    /// `OSErr` = `Int16`); the arguments are passed through untouched, so
    /// their concrete types never matter to the body.
    @objc func dispatchRawAppleEvent(_ theAppleEvent: UnsafePointer<AppleEvent>,
                                     withRawReply theReply: UnsafeMutablePointer<AppleEvent>,
                                     handlerRefCon handlerRefCon: UnsafeRawPointer?) -> Int16 {
        typealias DispatchFn = @convention(c) (AnyObject, Selector,
            UnsafePointer<AppleEvent>, UnsafeMutablePointer<AppleEvent>,
            UnsafeRawPointer?) -> Int16
        // Unreachable in practice: the wrapper's IMP exists in the manager's
        // slot only after a successful install, and install captures the
        // original IMP before the exchange. Defensive answer for the
        // impossible path: errAEEventNotHandled (-1708) — the event goes
        // unhandled rather than the wrapper fabricating a result.
        guard let imp = Self.capturedOriginalIMP else { return -1708 }
        let dispatch = unsafeBitCast(imp, to: DispatchFn.self)
        let err = dispatch(self,
                           sel_registerName("dispatchRawAppleEvent:withRawReply:handlerRefCon:"),
                           theAppleEvent, theReply, handlerRefCon)
        // Re-assert the suite registration AFTER the dispatch completed:
        // healthy case = identical-entry replacement (no-op); after a
        // fall-through dispatch = the synchronous restore that keeps the
        // custom surface answerable for the next event.
        Self.healAction()
        return err
    }
}

// MARK: - App delegate (GUI-path registration trigger)

/// Owns nothing itself — its single job is to fire registration once the
/// app has launched in GUI mode (piece 4c), and to install the dispatch
/// heal beside it (improvement req 3 — the registration it fires must
/// survive fall-through Apple events) and the standard-suite handlers
/// beside those (improvement req 4 — ScriptingStandardAEHandler.swift).
/// It also carries the QUIT path (quit/restart persistence requirement —
/// `applicationShouldTerminate` below): the library/session-state persist
/// before the app exits, and the LaunchServices OPEN path (default-
/// handler requirement — `application(_:open:)` below): opened magnet:
/// URLs and .torrent files forwarded to the app-layer open router. Owned
/// by the App struct through @NSApplicationDelegateAdaptor, so its
/// lifetime matches the app's.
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
        ScriptingAEDispatchHeal.installDispatchHeal()
        // Improvement req 4: the standard-suite handlers (core/'cnte',
        // core/'clos') register as a third, independent layer — Carbon
        // AEInstallEventHandler, beside the two NSAppleEventManager-layer
        // registrations above. See ScriptingStandardAEHandler.swift.
        ScriptingStandardAEHandler.install()
    }

    /// The LaunchServices OPEN path (default-handler requirement):
    /// NSApplication routes every item the system hands the app —
    /// `.torrent` files (Finder double-click, `open -a LittleTorrent
    /// <file>`) and `magnet:` URLs (a browser click) — to this method,
    /// in BOTH the cold-launch and already-running states (the app's
    /// Info.plist declares both kinds — project.yml's
    /// CFBundleURLTypes / CFBundleDocumentTypes — which is what makes
    /// the system route them here at all). The method forwards to the
    /// process-wide router, which lands each item in the torrent list
    /// through the EXISTING app-layer add path (TorrentOpenRouter.swift
    /// documents the routing, the save-location rule, and the edge
    /// cases — cold launch included: the router awaits the session
    /// bootstrap itself, so no opened item is ever dropped because the
    /// app was not ready yet).
    ///
    /// Not an Apple-event concern and deliberately NOT registered with
    /// NSAppleEventManager: odoc/rurl delivery is NSApplication's
    /// built-in machinery (the dispatch-heal notes record that these
    /// fall-through events are exactly what the heal keeps the custom
    /// surface healthy across — untouched here). The LT_SELFTEST path
    /// never delivers open events (the process exits during init, the
    /// same documented pattern as the registration above — no guard
    /// needed, stated here so the absence is deliberate).
    func application(_ sender: NSApplication, open urls: [URL]) {
        Task { @MainActor in
            TorrentOpenRouter.shared.handle(urls: urls)
        }
    }

    /// The quit path (quit/restart persistence requirement): persists the
    /// torrent library + session state BEFORE the app exits, so the next
    /// launch restores the list and each torrent's state. This is the app's
    /// REAL termination path — ⌘Q, the menu's Quit, and the Apple-event
    /// `quit` command all funnel through NSApplication's terminate flow
    /// into this method (verified interactively via `osascript -e 'quit
    /// app ...'`).
    ///
    /// Mechanics: returning `.terminateLater` tells NSApplication to wait;
    /// the persistence Task (bounded by construction — see
    /// AppSessionHolder.persistForTermination and
    /// TorrentListViewModel.persistTorrentStates' resume-save budget) runs
    /// on the main actor, then `reply(toApplicationShouldTerminate: true)`
    /// releases the terminate flow. The no-daemon decision's "gone the
    /// instant you quit" still holds: the reply is the exit gate, and the
    /// work before it is bounded (library write + concurrent resume-blob
    /// saves under a 5 s budget + the synchronous session-state write).
    ///
    /// With no bootstrapped view model (bootstrap never ran or failed)
    /// there is nothing to persist — `.terminateNow`, the pre-feature
    /// behavior, byte for byte.
    ///
    /// 🔴 TEST-PATH GUARD (the PreferencesHolder F12 discipline): the guard
    /// is `PreferencesHolder.isTestPath` — the THREE-signal detection (it
    /// subsumes the LT_SELFTEST check applicationDidFinishLaunching uses,
    /// and adds the two XCTest-hosted signals). A hosted XCTest run launches
    /// the REAL app; if its termination took the persist path, the test
    /// process would write the user's REAL persistence home (library.json +
    /// session-state.dat in the real resume directory) — exactly what F12
    /// forbids (the real domain stays byte-identical across test runs; the
    /// resume directory is this feature's analogue). On ANY test path the
    /// quit is immediate — the pre-feature behavior. The bootstrap's
    /// restore-side guard uses the same detection; this is its quit-side
    /// counterpart (regression-pinned by
    /// `testApplicationShouldTerminateIsTerminateNowOnAnyTestPath`).
    func applicationShouldTerminate(
        _ sender: NSApplication
    ) -> NSApplication.TerminateReply {
        guard !PreferencesHolder.isTestPath else {
            return .terminateNow
        }
        let holder = AppSessionHolder.shared
        guard holder.viewModel != nil else {
            return .terminateNow
        }
        Task { @MainActor in
            await holder.persistForTermination()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}
