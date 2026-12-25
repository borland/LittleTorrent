// LittleTorrent — app layer: standard-suite Apple events (improvement req 4).
//
// WHY THIS FILE EXISTS (req 4): the standard-suite osascript commands
// `count windows`, `close window 1`, and `activate` must work against the
// app. The wire formats below were established empirically during
// discovery with a temporary wire probe (since removed — its disposition
// is recorded in the handback):
//
//  - `count windows` arrives as core/'cnte' carrying a kocl parameter
//    (a 'type' descriptor holding 'cwin') and a typeNull directObject.
//  - `close window 1` arrives as core/'clos' whose directObject is an
//    'obj ' object specifier: a 4-item list
//    [enum 'indx' (form), type 'cwin' (class), long 1 (value), null].
//  - `activate` sends NO Apple event at all — Launch Services handles it
//    locally (no aevt-family probe hits for any activate spelling;
//    osascript exits 0). There is deliberately no handler here: bringing
//    the app forward is Launch Services' job, and registering anything
//    for it would be registering for an event that never arrives.
//
// WHY CARBON (AEInstallEventHandler) AND NOT NSAppleEventManager: the
// handler contract here returns OSErr — clean, standard error semantics
// for requests the app does not support (-1708/-1728 below), which the
// forwarder's void ObjC contract cannot express. The two registration
// layers coexist: Carbon-registered (class, id) pairs are answered here
// and never reach NSAppleEventManager's dispatch path, so the req-3
// dispatch heal (which re-asserts the LTor suite registration after
// every dispatch the manager performs) is untouched by these handlers.
//
// RELATIONSHIP TO REQ 3 (the dispatch heal): standard commands this app
// does NOT register (e.g. GURL/'gurl') still fall through to Cocoa's
// built-in scriptability fallback and still poison the custom surface
// when they do — the heal keeps protecting the LTor suite exactly as
// before. The pairs registered here are consumed by these handlers
// before any fallback can see them.
//
// SDEF STANCE: LittleTorrent.sdef keeps declaring ONLY the custom LTor
// suite. The standard-suite commands compile in osascript from the
// language's own standard-suite definitions — proven during discovery:
// the probe app (sdef = LTor only) RECEIVED core/'cnte' and core/'clos'
// from `count windows` / `close window 1`. Declaring a partial standard
// suite here would make the dictionary claim support for standard
// commands the app does not implement; the honest dictionary declares
// only what the app adds beyond the standard suite.
//
// WINDOW SEMANTICS (the documented contract):
//  - A window is COUNTABLE when it is on screen or minimized
//    (isVisible || isMiniaturized), is not a sheet (a sheet belongs to
//    its parent window), and is not an NSPanel (panels are auxiliary UI
//    — palettes, inspectors — not application windows).
//  - `count windows` returns the number of countable windows.
//  - `close window N` closes the Nth countable window in FRONT-TO-BACK
//    order (N is 1-based — AppleScript window indices run front to back).
//    Front-to-back order comes from the window server's on-screen list
//    (CGWindowListCopyWindowInfo: index 0 = frontmost, verified
//    empirically — a window ordered front last appears first, and
//    re-ordering flips it), matched to NSWindow by windowNumber.
//    NSApp.windows is creation order and is NOT front-to-back (verified:
//    it does not reorder when windows are ordered front); it serves only
//    as the tiebreak order for windows missing from the server list
//    (minimized/off-screen — never frontmost) and as the candidate pool.
//  - Closing uses performClose — the delegate-respecting close (a
//    .closable window closes through it; verified: a titled-only window
//    without .closable declines performClose, and the app's real windows
//    carry the full SwiftUI style mask). If a delegate vetoes the close,
//    the window stays and the handler still reports noErr: the standard
//    suite has no error code for a vetoed close, and the app's windows
//    set no veto. req-1 semantics are untouched: closing the last window
//    keeps the app alive with its session (AppSessionHolder retains the
//    view model and engine), and reopening re-shows the same state.
//  - Unsupported requests fail cleanly with standard error codes:
//    -1708 errAEEventNotHandled (wrong class, wrong form, wrong shape)
//    and -1728 errAENoSuchObject (index outside 1...count). These are
//    return codes of a REGISTERED handler — the event was consumed at
//    the Carbon layer and never reaches the fall-through fallback that
//    req 3 documents as the poison source. (The osascript gauntlet pins
//    this end-to-end: an unsupported standard request followed by a
//    healthy custom-suite command.)
//
// DESCRIPTOR READ DISCIPLINE (all verified empirically during
// discovery; the unit tests synthesize wires that match):
//  - typeWildCard as a desiredType FAILS on this host (-1700) — every
//    read below uses an explicit desired type.
//  - A 'type' descriptor (typeType) stores the 4CC as a native-endian
//    OSType; reading it back with desiredType typeType yields the OSType
//    value itself ('cwin' == 0x6377696E).
//  - An enum descriptor's typeChar coercion yields the 4CC's ASCII byte
//    order ('indx' reads back as bytes 69 6E 64 78).
//  - Parameters are read with AEGetParamPtr/AEGetParamDesc (AEGetAttributePtr
//    on a parameter fails -1701); list items with AEGetNthPtr.
//  - Coercing a parameter to typeNull succeeds ONLY for a null parameter
//    (explicit null -> 0; a list/'obj ' parameter -> -1700; absent ->
//    -1701) — that is the directObject-is-null check in 'cnte'.
//  - list-to-'obj ' coercion does not exist on this host (-1700): the
//    'clos' wire read copies the parameter as 'obj ' (identity for the
//    real wire), and the specifier parse (parseWindowIndex) is split out
//    as its own seam so it is testable against a plain-list copy —
//    AECountItems/AEGetNthPtr read list structure identically.
//
// THREADING: Carbon AE handlers run on the main thread (probe-verified;
// the same delivery guarantee the forwarder documents as A4). NSWindow
// access, performClose, and the CG window-list query all happen on the
// calling (main) thread.
//
// BOUNDARY DISCIPLINE (Q1(a)/D1): app-layer code — AppKit/Foundation/
// CoreGraphics only; never names a bridge type (the UI boundary audit
// greps Scripting/ for them, comments included).

import AppKit
import CoreGraphics
import Foundation

// MARK: - Wire constants

/// The FourCharCode constants for the standard-suite events handled here
/// and the descriptor structures osascript puts on the wire. Literal 4CCs
/// with the ASCII spelling in the comment — the same convention as
/// ScriptingAE's suite constants and LittleTorrent.sdef's code attributes.
enum ScriptingStandardAE {
    /// 'core' — the standard suite's event class.
    static let eventClassCore: UInt32 = 0x636F7265
    /// 'cnte' — count elements.
    static let idCountElements: UInt32 = 0x636E7465
    /// 'clos' — close.
    static let idClose: UInt32 = 0x636C6F73
    /// 'kocl' — the count-elements keyword parameter (the class to count).
    static let keywordKocl: UInt32 = 0x6B6F636C
    /// 'cwin' — the window class.
    static let classWindow: UInt32 = 0x6377696E
    /// 'obj ' — the object-specifier descriptor type (the wire form of
    /// `window 1`).
    static let typeObjectSpecifier: UInt32 = 0x6F626A20
    /// 'indx' — the enumerated index form (the form of `window N`).
    static let formIndex: UInt32 = 0x696E6478

    /// errAEEventNotHandled (-1708, MacErrors.h): the event is a valid
    /// standard-suite request this app does not handle — wrong class,
    /// wrong form, or wrong shape. The header constant does not import
    /// into scope; the literal-with-comment is the house convention (cf.
    /// ScriptingAEDispatchHeal's -1708 guard).
    static let notHandled: OSErr = -1708
    /// errAENoSuchObject (-1728, MacErrors.h): the specifier names a
    /// window that does not exist (index outside 1...count).
    static let noSuchObject: OSErr = -1728
}

// MARK: - Window facts + the countable predicate (pure seam)

/// The window properties the countable predicate consults — a value type
/// so the predicate's truth table is unit-testable without a window
/// server (the D6 seam discipline, cf. ScriptingAEDispatchHeal's statics).
struct ScriptingWindowFacts {
    /// NSWindow.isVisible.
    let isVisible: Bool
    /// NSWindow.isMiniaturized.
    let isMiniaturized: Bool
    /// NSWindow.sheetParent != nil — the window is presented as a sheet
    /// attached to a parent.
    let hasSheetParent: Bool
    /// The window is an NSPanel or subclass.
    let isPanel: Bool
}

// MARK: - The standard-suite handler

/// The standard-suite Apple-event handlers (improvement req 4): core/'cnte'
/// (count windows) and core/'clos' (close window N). See the file header
/// for the wire formats, the registration choice, the window semantics,
/// and the error-code contract.
enum ScriptingStandardAEHandler {

    // MARK: Countable windows

    /// Reads a live window's facts. Main thread only (AE delivery).
    static func facts(for window: NSWindow) -> ScriptingWindowFacts {
        ScriptingWindowFacts(
            isVisible: window.isVisible,
            isMiniaturized: window.isMiniaturized,
            hasSheetParent: window.sheetParent != nil,
            isPanel: window is NSPanel)
    }

    /// The documented countable contract (file header): on screen or
    /// minimized, not a sheet, not a panel.
    static func isCountable(_ facts: ScriptingWindowFacts) -> Bool {
        (facts.isVisible || facts.isMiniaturized)
            && !facts.hasSheetParent
            && !facts.isPanel
    }

    /// The countable windows among the given windows, in the given order.
    static func countableWindows(in windows: [NSWindow]) -> [NSWindow] {
        windows.filter { isCountable(facts(for: $0)) }
    }

    // MARK: Front-to-back ordering

    /// Orders the candidates front-to-back using the window server's
    /// on-screen list (the documented `close window N` index order).
    ///
    /// CGWindowListCopyWindowInfo(.optionOnScreenOnly,
    /// .excludeDesktopElements) returns on-screen windows front-to-back
    /// (index 0 = frontmost — verified empirically); entries carry the
    /// owning pid and the NSWindow.windowNumber, which is the match key.
    /// When the server list is unavailable (nil), the input order is
    /// returned unchanged — a documented degradation, never a crash.
    static func frontToBack(_ candidates: [NSWindow]) -> [NSWindow] {
        guard let list = CGWindowListCopyWindowInfo(
                [.optionOnScreenOnly, .excludeDesktopElements],
                kCGNullWindowID) as? [[String: Any]] else {
            return candidates
        }
        let pid = Int(ProcessInfo.processInfo.processIdentifier)
        var position: [Int: Int] = [:] // windowNumber -> server-list index
        for (index, entry) in list.enumerated() {
            guard (entry[kCGWindowOwnerPID as String] as? NSNumber)?.intValue == pid,
                  let number = (entry[kCGWindowNumber as String] as? NSNumber)?.intValue
            else { continue }
            // First (frontmost) entry for a window number wins.
            if position[number] == nil { position[number] = index }
        }
        return frontToBack(candidates, cgPosition: position)
    }

    /// The pure ordering step (test seam): candidates whose windowNumber
    /// appears in cgPosition are placed by that position (front-first;
    /// equal positions keep input order), and the rest — minimized or
    /// off-screen windows, which are never frontmost — follow in input
    /// order.
    static func frontToBack(_ candidates: [NSWindow],
                            cgPosition: [Int: Int]) -> [NSWindow] {
        let placed = candidates.enumerated()
            .compactMap { (inputOrder, window) -> (cgIndex: Int, inputOrder: Int, window: NSWindow)? in
                guard let cgIndex = cgPosition[window.windowNumber] else { return nil }
                return (cgIndex, inputOrder, window)
            }
            .sorted { (lhs, rhs) in
                if lhs.cgIndex != rhs.cgIndex { return lhs.cgIndex < rhs.cgIndex }
                return lhs.inputOrder < rhs.inputOrder
            }
            .map { $0.window }
        let unplaced = candidates.filter { cgPosition[$0.windowNumber] == nil }
        return placed + unplaced
    }

    // MARK: 'clos' — specifier parse + close

    /// Parses an object-specifier descriptor (the 'obj ' copy of a
    /// core/'clos' event's directObject) into a 1-based window index.
    ///
    /// Wire shape (probe-verified on the real event): a 4-item list
    ///   [enum 'indx' (form), type 'cwin' (class), long N (value), null
    ///   (comparison)].
    /// Only the index form of the window class is supported. Anything
    /// else — other forms ('id ' and friends), other classes, malformed
    /// lists — returns nil, which the caller maps to -1708.
    ///
    /// Reads use explicit desired types (file header, descriptor-read
    /// discipline): typeChar for the enum form (its coercion yields the
    /// 4CC's ASCII bytes), typeType for the class (the read yields the
    /// OSType value), typeSInt32 for the value. Item 4 (the comparison
    /// slot) is null on the wire and is not read.
    static func parseWindowIndex(_ specifier: UnsafePointer<AEDesc>) -> Int? {
        var itemCount: Int = 0
        guard AECountItems(specifier, &itemCount) == noErr, itemCount == 4 else {
            return nil
        }
        // Item 1 — form: enum 'indx' (4 ASCII bytes via typeChar).
        var formBytes = [UInt8](repeating: 0, count: 4)
        var actualForm: Int = 0
        let formErr = formBytes.withUnsafeMutableBytes {
            AEGetNthPtr(specifier, 1, typeChar, nil, nil,
                        $0.baseAddress, 4, &actualForm)
        }
        guard formErr == noErr, actualForm == 4 else { return nil }
        let form = UInt32(formBytes[0]) << 24 | UInt32(formBytes[1]) << 16
                 | UInt32(formBytes[2]) << 8 | UInt32(formBytes[3])
        guard form == ScriptingStandardAE.formIndex else { return nil }
        // Item 2 — class: 'cwin' (typeType read = the OSType value).
        var classCode: UInt32 = 0
        var actualClass: Int = 0
        let classErr = withUnsafeMutablePointer(to: &classCode) {
            AEGetNthPtr(specifier, 2, typeType, nil, nil, $0, 4, &actualClass)
        }
        guard classErr == noErr, classCode == ScriptingStandardAE.classWindow else {
            return nil
        }
        // Item 3 — value: the 1-based index.
        var value: Int32 = 0
        var actualValue: Int = 0
        let valueErr = withUnsafeMutablePointer(to: &value) {
            AEGetNthPtr(specifier, 3, typeSInt32, nil, nil, $0, 4, &actualValue)
        }
        guard valueErr == noErr else { return nil }
        return Int(value)
    }

    /// Closes the window at the given 1-based front-to-back index among
    /// the ordered candidates. Returns noErr when the close was performed;
    /// -1728 when the index names no window (0, negative, or beyond the
    /// count — the standard "no such object" answer).
    ///
    /// performClose is the delegate-respecting close (file header). The
    /// caller supplies the front-to-back ordered, countable list — the
    /// ordering seam (frontToBack) and the selection seam (this function)
    /// are tested independently and composed in one test.
    static func close(windowAt index: Int, among candidates: [NSWindow]) -> OSErr {
        guard index >= 1, index <= candidates.count else {
            return ScriptingStandardAE.noSuchObject
        }
        candidates[index - 1].performClose(nil)
        return 0 // noErr — the noErr constant imports as OSStatus (Int32); OSErr is Int16
    }

    // MARK: Wire entry points (the shapes the Carbon handlers call)

    /// Handles core/'cnte' (count elements).
    ///
    /// Supported request: kocl == 'cwin' AND a typeNull directObject
    /// (count all windows). Everything else — another class, a subset
    /// specifier, a missing kocl — returns -1708: the event is consumed
    /// at the Carbon layer and answered with a standard error (file
    /// header, error-code contract).
    ///
    /// On success writes the count as a typeSInt32 directObject parameter
    /// into the reply and returns noErr.
    static func handleCountElements(_ event: UnsafePointer<AppleEvent>,
                                    reply: UnsafeMutablePointer<AppleEvent>,
                                    windows: [NSWindow]) -> OSErr {
        // The kocl parameter — a 'type' descriptor on the wire; the
        // typeType read yields the class value itself.
        var koclCode: UInt32 = 0
        var actualKocl: Int = 0
        let koclErr = withUnsafeMutablePointer(to: &koclCode) {
            AEGetParamPtr(event, ScriptingStandardAE.keywordKocl, typeType,
                          nil, $0, 4, &actualKocl)
        }
        guard koclErr == noErr, actualKocl == 4,
              koclCode == ScriptingStandardAE.classWindow else {
            return ScriptingStandardAE.notHandled
        }
        // The directObject must be typeNull (count all). Coercion to
        // typeNull succeeds only for a null parameter (file header,
        // descriptor-read discipline); a subset specifier (`count windows
        // whose ...`) or an absent parameter is not supported -> -1708.
        var nullDesc = AEDesc()
        let nullErr = AEGetParamDesc(event, keyDirectObject, typeNull, &nullDesc)
        if nullErr == noErr { AEDisposeDesc(&nullDesc) }
        guard nullErr == noErr else {
            return ScriptingStandardAE.notHandled
        }
        // Count and reply.
        let count = Int32(countableWindows(in: windows).count)
        var value = count
        let putErr = withUnsafePointer(to: &value) {
            AEPutParamPtr(reply, keyDirectObject, typeSInt32, $0, 4)
        }
        guard putErr == 0 else { return putErr }
        return 0 // noErr — see close(windowAt:among:) for the type note
    }

    /// Handles core/'clos' (close).
    ///
    /// Supported request: the directObject is an 'obj ' object specifier
    /// with form 'indx' and class 'cwin' — the wire form of
    /// `close window N`. The parameter is copied as 'obj ' (identity for
    /// the real wire; list-to-'obj ' coercion does not exist on this
    /// host, so a non-'obj ' parameter fails here and is answered -1708
    /// rather than misparsed). Parse failure -> -1708; index out of
    /// range -> -1728; otherwise performClose on the selected window ->
    /// noErr (empty reply — the standard close carries no data).
    static func handleClose(_ event: UnsafePointer<AppleEvent>,
                            windows: [NSWindow]) -> OSErr {
        var specifier = AEDesc()
        let copyErr = AEGetParamDesc(event, keyDirectObject,
                                     ScriptingStandardAE.typeObjectSpecifier,
                                     &specifier)
        guard copyErr == noErr else {
            return ScriptingStandardAE.notHandled
        }
        defer { AEDisposeDesc(&specifier) }
        guard let index = parseWindowIndex(&specifier) else {
            return ScriptingStandardAE.notHandled
        }
        return close(windowAt: index,
                     among: frontToBack(countableWindows(in: windows)))
    }

    // MARK: Install (registration + test seam)

    /// The AEInstallEventHandler results, one per registered pair — the
    /// test seam the host-process pin asserts on (cf. the heal's
    /// capturedOriginalIMP pin): [noErr, noErr] means both handlers are
    /// live. internal(get) / private(set).
    static private(set) var installErrs: [OSErr] = []

    /// Guards against a double install: AEInstallEventHandler CHAINS
    /// handlers for the same (class, id) on repeated calls (a second
    /// registration would double-handle every event). The app delegate
    /// fires once per process; the guard makes the once-ness explicit
    /// rather than relying on the call site (cf. the heal's installed
    /// guard).
    private static var installed = false

    /// true when both registrations returned noErr — the host-process
    /// pin's assertion target.
    static var installSucceeded: Bool {
        installErrs.count == 2 && installErrs.allSatisfy { $0 == noErr }
    }

    /// Installs both standard-suite handlers with the Apple Event Manager.
    /// Called once from ScriptingAppDelegate on the GUI path, beside the
    /// LTor forwarder registration and the dispatch heal — three
    /// independent registration layers (file header, "why Carbon").
    static func install() {
        guard !installed else { return }
        // AEEventHandlerUPP imports as a plain C function-pointer type
        // whose signature matches the trampolines exactly, so the
        // conversion is direct. (unsafeBitCast of a Swift function VALUE
        // traps — established during discovery: the original probe's
        // EXC_BREAKPOINT.)
        let countHandler: AEEventHandlerUPP = standardCountHandler
        let closeHandler: AEEventHandlerUPP = standardCloseHandler
        installErrs = [
            AEInstallEventHandler(ScriptingStandardAE.eventClassCore,
                                  ScriptingStandardAE.idCountElements,
                                  countHandler, nil, false),
            AEInstallEventHandler(ScriptingStandardAE.eventClassCore,
                                  ScriptingStandardAE.idClose,
                                  closeHandler, nil, false),
        ]
        installed = true
    }
}

// MARK: - Carbon trampolines (file-private)

/// The AEEventHandlerUPP-shaped entry for core/'cnte': bridges the raw
/// Apple-event pointers to the testable handler, supplying the live
/// window list. Main thread (AE delivery).
private func standardCountHandler(_ theAppleEvent: UnsafePointer<AppleEvent>?,
                                  _ reply: UnsafeMutablePointer<AppleEvent>?,
                                  _ refcon: UnsafeMutableRawPointer?) -> Int16 {
    guard let theAppleEvent, let reply else {
        // Unreachable in practice: the AE Manager always passes both
        // descriptors. Defensive answer for the impossible path: the
        // event goes unhandled rather than fabricating a count (house
        // discipline, cf. the heal's capturedOriginalIMP guard).
        return ScriptingStandardAE.notHandled
    }
    return ScriptingStandardAEHandler.handleCountElements(
        theAppleEvent, reply: reply,
        windows: NSApplication.shared.windows)
}

/// The AEEventHandlerUPP-shaped entry for core/'clos': the close
/// consumes the event and answers noErr/-1728/-1708; the reply descriptor
/// is deliberately untouched (the standard close carries no data).
private func standardCloseHandler(_ theAppleEvent: UnsafePointer<AppleEvent>?,
                                  _ reply: UnsafeMutablePointer<AppleEvent>?,
                                  _ refcon: UnsafeMutableRawPointer?) -> Int16 {
    guard let theAppleEvent else {
        return ScriptingStandardAE.notHandled
    }
    return ScriptingStandardAEHandler.handleClose(
        theAppleEvent, windows: NSApplication.shared.windows)
}