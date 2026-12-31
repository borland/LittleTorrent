// LittleTorrent — app layer: Apple-event registration.
//
// The real handler needs a live TorrentListViewModel, which only exists
// after the composition root's async bootstrap — so registration and
// handler availability are two moments. At launch the app delegate
// registers the static ScriptingAEForwarder with NSAppleEventManager for
// every command event id; once bootstrap completes, the composition root
// installs the real handler into it. Until then, a sender that wants a
// reply gets the suite's own error envelope ("still starting up") —
// honest, and the shape the tests assert on.
//
// Retention (hard requirement): NSAppleEventManager does NOT retain
// registered handlers, and the SwiftUI App struct is recreated freely —
// so the registered object is the process-lifetime static forwarder.
//
// Boundary rule: app-layer code never names a bridge type (see
// ScriptingCommands.swift).
//
// The file also carries the dispatch heal — the swizzle that keeps the
// registration ALIVE across Apple events the manager dispatches without
// a registered handler (ScriptingAEDispatchHeal below).

import AppKit
import Foundation

// MARK: - Forwarder (the object NSAppleEventManager holds)

/// The static holder registered with NSAppleEventManager — stands in for
/// the real ScriptingEventHandler from app launch until the composition
/// root installs one.
///
/// Registration is per-(class, id): the SDK documents no wildcard event
/// id, so each command id gets its own entry. Before installation, a
/// sender that wants a reply gets the suite's error envelope; a typeNull
/// reply is left untouched — nothing is fabricated.
///
/// Threading: `installHandler` runs on the main actor (bootstrap is
/// @MainActor); AE delivery runs on the main thread. The lock-guarded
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
    /// the same (class, id) replaces it per the SDK's documented semantics.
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
            // No view model yet: answer with the suite's error envelope
            // rather than fabricating a result.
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
/// reach the forwarder and the sender gets an immediate empty reply. The
/// app stays healthy (natively-handled events like aevt/'quit keep
/// working); only a process restart restores the surface. `activate` is
/// NOT among the fall-throughs: it sends no Apple event at all.
///
/// THE MECHANISM (empirical — the corrupted state is private to the
/// framework): the fall-through goes through Cocoa's built-in sdef-driven
/// script-command fallback, which leaves the manager's dispatch state
/// such that later events WITH registered handlers are no longer
/// dispatched to them. Evidence: registering a handler for the very
/// (class, id) that would fall through prevents the degradation, and ANY
/// subsequent `setEventHandler` call restores dispatch.
///
/// THE FIX: swizzle the manager's per-event dispatch entry point,
/// `dispatchRawAppleEvent:withRawReply:handlerRefCon:` — every received
/// Apple event passes through it — so the suite's registration is
/// re-asserted after each dispatch COMPLETES. The re-assertion is
/// idempotent (setEventHandler replaces an existing registration), runs
/// on the main thread, and touches nothing but the event manager's table.
/// Healthy case: an identical-entry replacement (no-op). The fall-through
/// event itself is dispatched EXACTLY as before — the built-in machinery
/// still answers unsupported standard commands with their usual errors
/// (-1708, -1728) — so no standard-suite behavior is added or changed;
/// only the registration's survival is.
///
/// WHY NOT THE ALTERNATIVES: sentinel handlers can't enumerate the
/// open-ended set of events a sender might use (and would fabricate
/// replies); a periodic re-registration timer leaves a race window
/// between a fall-through dispatch and the next tick. The dispatch-level
/// re-assertion is event-driven and synchronous.
///
/// Threading: install runs once on the main thread at launch; dispatch
/// and the re-assertion run on the main thread. The statics below are
/// main-thread-only; no locking (re-entrant delivery is tolerated and
/// re-assertion is idempotent).
final class ScriptingAEDispatchHeal: NSObject {

    /// The original dispatch implementation, captured at install time.
    /// The wrapper calls it THROUGH this IMP: calling the same selector on
    /// self would re-enter the wrapper — infinite recursion (observed:
    /// 87,104 levels deep, stack exhaustion). Tests install a recording fake.
    static var capturedOriginalIMP: IMP?

    /// What runs after each dispatch completes: re-assert the suite
    /// registration. Tests swap in a recorder and assert the call happens
    /// AFTER the dispatch, never before.
    static var healAction: () -> Void = {
        ScriptingAEForwarder.shared.registerWithAppleEventManager()
    }

    /// Guards against a double install: `method_exchangeImplementations`
    /// called a second time would swap the wrapper back out.
    private static var installed = false

    /// Installs the heal — once, on the GUI path only (the app delegate
    /// guards the selftest environment; the selftest path never registers
    /// AEs at all). On the (impossible) method-lookup failure the app runs
    /// with the pre-fix behavior rather than crashing.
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
        // wrapper — method_getImplementation would hand back the wrapper
        // (self-recursion).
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
    /// the heal action afterwards. Signature mirrors the SDK declaration
    /// (`OSErr` = `Int16`).
    @objc func dispatchRawAppleEvent(_ theAppleEvent: UnsafePointer<AppleEvent>,
                                     withRawReply theReply: UnsafeMutablePointer<AppleEvent>,
                                     handlerRefCon handlerRefCon: UnsafeRawPointer?) -> Int16 {
        typealias DispatchFn = @convention(c) (AnyObject, Selector,
            UnsafePointer<AppleEvent>, UnsafeMutablePointer<AppleEvent>,
            UnsafeRawPointer?) -> Int16
        // Unreachable in practice — install captures the original IMP
        // before the exchange. Defensive answer for the impossible path:
        // errAEEventNotHandled (-1708) rather than fabricating a result.
        guard let imp = Self.capturedOriginalIMP else { return -1708 }
        let dispatch = unsafeBitCast(imp, to: DispatchFn.self)
        let err = dispatch(self,
                           sel_registerName("dispatchRawAppleEvent:withRawReply:handlerRefCon:"),
                           theAppleEvent, theReply, handlerRefCon)
        // Re-assert the registration AFTER the dispatch completed —
        // identical-entry replacement (no-op) when healthy; the
        // synchronous restore after a fall-through dispatch.
        Self.healAction()
        return err
    }
}

// MARK: - App delegate (GUI-path registration trigger)

/// Fires registration once the app launches in GUI mode: the AE
/// forwarder, the dispatch heal, and the standard-suite handlers — three
/// independent registration layers. Also carries the quit path
/// (`applicationShouldTerminate` below) and the LaunchServices open path
/// (`application(_:open:)` below). Owned by the App struct through
/// @NSApplicationDelegateAdaptor.
///
/// GUI path only: the selftest path exits the process during init, before
/// launch completes. The environment guard states that rule explicitly so
/// a future harness change can't silently turn the selftest path into an
/// AE-registering one.
final class ScriptingAppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        guard ProcessInfo.processInfo.environment["LT_SELFTEST"] == nil else {
            return
        }
        ScriptingAEForwarder.shared.registerWithAppleEventManager()
        ScriptingAEDispatchHeal.installDispatchHeal()
        // Standard-suite handlers register through Carbon
        // AEInstallEventHandler — a third, independent layer. See
        // ScriptingStandardAEHandler.swift.
        ScriptingStandardAEHandler.install()
    }

    /// LaunchServices open path: `.torrent` files and `magnet:` URLs in
    /// BOTH cold-launch and already-running states (the Info.plist
    /// declares both kinds, which is what makes the system route them
    /// here). The router awaits the session bootstrap itself, so no opened
    /// item is dropped because the app wasn't ready.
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
    /// the app exits — ⌘Q, the menu's Quit, and the AE `quit` command all
    /// funnel here. Returning `.terminateLater` makes NSApplication wait;
    /// the persistence Task runs on the main actor, then
    /// `reply(toApplicationShouldTerminate: true)` releases the flow. The
    /// work is bounded: library write + concurrent resume-blob saves under
    /// a 5 s budget + session-state write. No bootstrapped view model ->
    /// nothing to persist -> `.terminateNow`.
    ///
    /// Test-path guard: a hosted XCTest run launches the REAL app; on a
    /// test path the quit is immediate — `PreferencesHolder.isTestPath`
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
