// LittleTorrent — app layer: Apple-event registration.
//
// The real handler needs a live TorrentListViewModel, which only exists
// after the composition root's async bootstrap — so registration and
// handler availability are two moments. At launch the app delegate
// registers a static forwarder with NSAppleEventManager for every command
// event id; once bootstrap completes, the composition root installs the
// real handler into the forwarder. Until then the forwarder answers with
// the suite's own error envelope ("still starting up") — honest, and the
// same shape the tests assert on.
//
// Retention (a hard requirement): NSAppleEventManager does NOT retain
// registered handlers, and the SwiftUI App struct is recreated freely —
// so the object registered with the event manager is the static
// ScriptingAEForwarder.shared, retained for the process lifetime.
//
// Boundary rule: app-layer code never names a bridge type (see
// ScriptingCommands.swift).
//
// The file also carries the dispatch heal — the swizzle that keeps the
// registration above ALIVE across Apple events the manager dispatches
// without a registered handler. See ScriptingAEDispatchHeal below for
// the defect, the mechanism, and the evidence.

import AppKit
import Foundation

// MARK: - Forwarder (the object NSAppleEventManager holds)

/// The static holder registered with NSAppleEventManager — stands in for
/// the real ScriptingEventHandler from app launch until the composition
/// root installs one.
///
///  - `registerWithAppleEventManager()` registers this forwarder for each
///    command event id. Registration is per-(class, id): the SDK
///    documents no wildcard event id, so each id gets its own entry.
///  - `installHandler(_:)` hands the real handler over; from then on
///    events are forwarded to it. Before installation, a sender that
///    wants a reply gets the suite's error envelope; a typeNull reply is
///    left untouched and nothing is fabricated.
///
/// Threading: `installHandler` runs on the main actor (bootstrap is
/// @MainActor); AE delivery runs on the main thread. The one guarded
/// slot is handoff plumbing, not re-entrancy machinery.
final class ScriptingAEForwarder: NSObject {

    /// The single forwarder, retained for the process lifetime — the
    /// event manager does not retain handlers.
    static let shared = ScriptingAEForwarder()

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

    /// Registers this forwarder for every command event id. Re-registering
    /// the same (class, id) replaces the handler per the SDK's documented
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

    func installHandler(_ handler: ScriptingEventHandler) {
        lock.lock()
        self.handler = handler
        lock.unlock()
    }

    /// The same handler contract the real handler implements — the event
    /// manager messages whichever object it holds.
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

// MARK: - Dispatch heal (fall-through AE poisoning)

/// Keeps the suite's registration alive across Apple events that
/// `NSAppleEventManager` dispatches WITHOUT a registered handler.
///
/// THE DEFECT (reproduced deterministically on macOS 27.3 / 26C62):
/// sending any standard-suite command the app doesn't register a handler
/// for — `close window 1` (core/'clos'), `count windows` (core/'cnte'),
/// `get URL` (GURL/'gurl'), or LaunchServices' aevt/'rapp' reopen —
/// PERMANENTLY degrades the custom surface: later 'LTor' commands never
/// reach the registered forwarder and the sender gets an immediate empty
/// reply (AppleScript renders it `missing value`). The app itself stays
/// healthy — natively-handled events like aevt/'quit' keep working — and
/// only a process restart used to restore the surface. Note `activate`
/// is NOT among the fall-throughs: it sends no Apple event at all in any
/// app state, so it can't fall through. The aevt-family events that
/// genuinely arrive are LaunchServices' own, e.g. 'rapp'.
///
/// THE MECHANISM (empirical — the corrupted state is private to the
/// framework; NSAppleEventManager has no inspection API): the
/// fall-through goes through Cocoa's built-in sdef-driven script-command
/// fallback, and that fallback leaves the manager's dispatch state such
/// that later events WITH registered handlers are no longer dispatched to
/// them. Evidence: registering a handler for the very (class, id) that
/// would otherwise fall through prevents the degradation entirely, and
/// ANY subsequent `setEventHandler` call restores dispatch.
///
/// THE FIX: swizzle the manager's per-event dispatch entry point,
/// `dispatchRawAppleEvent:withRawReply:handlerRefCon:` — every received
/// Apple event passes through it — so the suite's registration is
/// re-asserted after each dispatch COMPLETES. The re-assertion is
/// idempotent (setEventHandler replaces an existing registration for the
/// same class/id), runs on the main thread, and touches nothing but the
/// event manager's table — the forwarder's handler slot is not involved.
/// In the healthy case it replaces the eight entries with identical ones
/// (a no-op); after a fall-through dispatch it restores handler dispatch
/// synchronously, before the next event can arrive. The fall-through
/// event itself is dispatched EXACTLY as before — the built-in machinery
/// still answers unsupported standard commands with their usual errors
/// (-1708 for core/'clos' and core/'cnte', -1728 for GURL/'gurl') — so
/// no standard-suite behavior is added or changed; only the registration's
/// survival is.
///
/// WHY NOT THE ALTERNATIVES: sentinel handlers can't enumerate the
/// open-ended set of events a sender might use (and a sentinel that
/// answers on the app's behalf would fabricate replies for commands the
/// app doesn't implement); a periodic re-registration timer leaves a race
/// window between a fall-through dispatch and the next tick. The
/// dispatch-level re-assertion is event-driven and synchronous.
///
/// Threading: install runs once on the main thread at launch; dispatch
/// and the re-assertion run on the main thread. The statics below are
/// main-thread-only; no locking (re-entrant delivery is tolerated and
/// re-assertion is idempotent).
final class ScriptingAEDispatchHeal: NSObject {

    /// The original dispatch implementation, captured at install time.
    /// The wrapper calls it THROUGH this IMP: calling the same selector on
    /// self would re-enter the wrapper (the manager's method slot now
    /// holds the wrapper) — infinite recursion (observed: 87,104 levels
    /// deep, stack exhaustion). Tests install a recording fake.
    static var capturedOriginalIMP: IMP?

    /// What runs after each dispatch completes: re-assert the suite
    /// registration. Tests swap in a recorder and assert the call happens
    /// AFTER the dispatch, never before.
    static var healAction: () -> Void = {
        ScriptingAEForwarder.shared.registerWithAppleEventManager()
    }

    /// Guards against a double install: `method_exchangeImplementations`
    /// called a second time would swap the wrapper back out (uninstalling
    /// the heal).
    private static var installed = false

    /// Installs the heal — once, on the GUI path only (the app delegate
    /// guards the selftest environment; the selftest path never registers
    /// AEs at all). Both `class_getInstanceMethod` lookups are
    /// unreachable-on-supported-OS; on the (impossible) failure the app
    /// runs with the pre-fix behavior rather than crashing.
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
        // Capture BEFORE the exchange: afterwards this slot holds the
        // wrapper, and `method_getImplementation` would hand back the
        // wrapper — self-recursion.
        capturedOriginalIMP = method_getImplementation(original)
        method_exchangeImplementations(original, heal)
        installed = true
    }

    /// The wrapped dispatch implementation — the ObjC runtime messages it
    /// for EVERY received Apple event. The receiver is the shared
    /// `NSAppleEventManager` instance, NOT this class: the body must use
    /// only the statics above, never instance state.
    ///
    /// Contract: call the captured original with the receiver, selector,
    /// and arguments exactly as received; return its result unchanged; run
    /// the heal action afterwards. The signature mirrors the SDK
    /// declaration (`OSErr` = `Int16`); arguments pass through untouched,
    /// so their concrete types never matter to the body.
    @objc func dispatchRawAppleEvent(_ theAppleEvent: UnsafePointer<AppleEvent>,
                                     withRawReply theReply: UnsafeMutablePointer<AppleEvent>,
                                     handlerRefCon handlerRefCon: UnsafeRawPointer?) -> Int16 {
        typealias DispatchFn = @convention(c) (AnyObject, Selector,
            UnsafePointer<AppleEvent>, UnsafeMutablePointer<AppleEvent>,
            UnsafeRawPointer?) -> Int16
        // Unreachable in practice — install captures the original IMP
        // before the exchange, so the wrapper only exists once it's set.
        // Defensive answer for the impossible path: errAEEventNotHandled
        // (-1708) rather than fabricating a result.
        guard let imp = Self.capturedOriginalIMP else { return -1708 }
        let dispatch = unsafeBitCast(imp, to: DispatchFn.self)
        let err = dispatch(self,
                           sel_registerName("dispatchRawAppleEvent:withRawReply:handlerRefCon:"),
                           theAppleEvent, theReply, handlerRefCon)
        // Re-assert the registration AFTER the dispatch completed —
        // healthy case is an identical-entry replacement (no-op); after a
        // fall-through dispatch this is the synchronous restore that keeps
        // the custom surface answerable for the next event.
        Self.healAction()
        return err
    }
}

// MARK: - App delegate (GUI-path registration trigger)

/// Fires registration once the app launches in GUI mode: the AE
/// forwarder, the dispatch heal, and the standard-suite handlers — three
/// independent registration layers.
///
/// Also carries the quit path (`applicationShouldTerminate` below —
/// persists library/session state before exit) and the LaunchServices
/// open path (`application(_:open:)` below — opened magnet: URLs and
/// .torrent files forwarded to the app-layer open router). Owned by the
/// App struct through @NSApplicationDelegateAdaptor, so its lifetime
/// matches the app's.
///
/// GUI path only: the selftest path exits the process during init, before
/// launch completes — applicationDidFinishLaunching never fires there.
/// The environment guard below states that rule explicitly instead of
/// relying on the exit timing, so a future harness change can't silently
/// turn the selftest path into an AE-registering one.
final class ScriptingAppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        guard ProcessInfo.processInfo.environment["LT_SELFTEST"] == nil else {
            return
        }
        ScriptingAEForwarder.shared.registerWithAppleEventManager()
        ScriptingAEDispatchHeal.installDispatchHeal()
        // The standard-suite handlers register through Carbon
        // AEInstallEventHandler — a third, independent layer beside the
        // two NSAppleEventManager registrations above. See
        // ScriptingStandardAEHandler.swift.
        ScriptingStandardAEHandler.install()
    }

    /// LaunchServices open path: NSApplication routes every item the
    /// system hands the app — `.torrent` files (Finder double-click,
    /// `open -a`) and `magnet:` URLs (a browser click) — here, in BOTH
    /// the cold-launch and already-running states (the Info.plist
    /// declares both kinds, which is what makes the system route them
    /// here at all). The router awaits the session bootstrap itself, so
    /// no opened item is ever dropped because the app wasn't ready.
    ///
    /// Not an Apple-event concern and deliberately NOT registered with
    /// NSAppleEventManager: odoc/rurl delivery is NSApplication's
    /// built-in machinery.
    func application(_ sender: NSApplication, open urls: [URL]) {
        Task { @MainActor in
            TorrentOpenRouter.shared.handle(urls: urls)
        }
    }

    /// The quit path: persists the torrent library + session state BEFORE
    /// the app exits, so the next launch restores the list and each
    /// torrent's state. This is the app's real termination path — ⌘Q, the
    /// menu's Quit, and the Apple-event `quit` command all funnel through
    /// NSApplication's terminate flow into this method.
    ///
    /// Mechanics: returning `.terminateLater` tells NSApplication to wait;
    /// the persistence Task runs on the main actor, then
    /// `reply(toApplicationShouldTerminate: true)` releases the flow. The
    /// work before the reply is bounded — library write + concurrent
    /// resume-blob saves under a 5 s budget + the session-state write.
    /// With no bootstrapped view model there is nothing to persist —
    /// `.terminateNow`.
    ///
    /// Test-path guard: a hosted XCTest run launches the REAL app; if its
    /// termination took the persist path it would write the user's REAL
    /// persistence home (library.json + session-state.dat). On ANY test
    /// path the quit is immediate — `PreferencesHolder.isTestPath`
    /// subsumes the LT_SELFTEST check and adds the two XCTest-hosted
    /// signals.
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
