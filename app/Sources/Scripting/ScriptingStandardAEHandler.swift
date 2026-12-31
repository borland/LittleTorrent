// LittleTorrent — app layer: standard-suite Apple events.
//
// `count windows` and `close window 1` must work against the app. Wire
// formats established empirically:
//
//  - `count windows` arrives as core/'cnte' with a kocl parameter (a
//    'type' descriptor holding 'cwin') and a typeNull directObject.
//  - `close window 1` arrives as core/'clos' whose directObject is an
//    'obj ' specifier: [enum 'indx', type 'cwin', long N, null].
//  - `activate` sends NO Apple event — Launch Services handles it
//    locally; deliberately no handler here.
//
// WHY CARBON (AEInstallEventHandler) AND NOT NSAppleEventManager: the
// contract returns OSErr — clean standard error semantics (-1708/-1728)
// the forwarder's void ObjC contract cannot express. Carbon-registered
// pairs are answered here and never reach NSAppleEventManager's dispatch
// path, so the dispatch heal is untouched. Unregistered standard commands
// (e.g. GURL/'gurl') still fall through and still poison the surface —
// the heal keeps protecting the LTor suite exactly as before.
//
// SDEF STANCE: LittleTorrent.sdef declares ONLY the custom LTor suite —
// standard commands compile from the language's own definitions, and a
// partial standard suite would make the dictionary claim support for
// commands the app doesn't implement.
//
// WINDOW SEMANTICS:
//  - Countable: on screen or minimized, not a sheet (a sheet belongs to
//    its parent), not an NSPanel (auxiliary UI, not an app window).
//  - `close window N` closes the Nth countable window front-to-back
//    (1-based). Front-to-back order comes from the window server's
//    on-screen list (CGWindowListCopyWindowInfo: index 0 = frontmost),
//    matched to NSWindow by windowNumber. NSApp.windows is creation
//    order, NOT front-to-back; it serves only as tiebreak order and
//    candidate pool for windows missing from the server list (never
//    frontmost).
//  - Closing uses performClose — the delegate-respecting close. A vetoed
//    close keeps the window and still reports noErr: the standard suite
//    has no error code for a vetoed close. Closing the last window keeps
//    the app alive (AppSessionHolder retains view model + engine).
//  - Unsupported requests fail with standard codes: -1708
//    errAEEventNotHandled (wrong class, form, or shape) and -1728
//    errAENoSuchObject (index outside 1...count). These are return codes
//    of a REGISTERED handler — consumed at the Carbon layer, never
//    reaching the fall-through fallback the heal documents as the poison
//    source.
//
// DESCRIPTOR READ DISCIPLINE (all verified empirically; unit tests
// synthesize matching wires):
//  - typeWildCard as desiredType fails (-1700) — every read uses an
//    explicit desired type.
//  - A 'type' descriptor stores the 4CC native-endian; reading with
//    typeType yields the OSType itself ('cwin' == 0x6377696E). An enum's
//    typeChar coercion yields the 4CC's ASCII byte order.
//  - Parameters: AEGetParamPtr/AEGetParamDesc (AEGetAttributePtr on a
//    parameter fails -1701); list items: AEGetNthPtr.
//  - Coercing to typeNull succeeds ONLY for a null parameter (explicit
//    null -> 0; list -> -1700; absent -> -1701) — the directObject-null
//    check in 'cnte'.
//  - list-to-'obj ' coercion doesn't exist: the 'clos' wire read copies
//    the parameter as 'obj ' (identity for the real wire); the specifier
//    parse (parseWindowIndex) is split out so it's testable against a
//    plain-list copy.
//
// THREADING: Carbon AE handlers run on the main thread; NSWindow access,
// performClose, and the CG window-list query all happen there.
//
// Boundary rule: app-layer code never names a bridge type (see
// ScriptingCommands.swift).

import AppKit
import CoreGraphics
import Foundation

// MARK: - Wire constants

/// FourCharCode constants for the standard-suite events and the
/// descriptor structures osascript puts on the wire. Literal 4CCs with
/// the ASCII spelling in the comment — house convention.
enum ScriptingStandardAE {
    /// 'core' — the standard suite's event class.
    static let eventClassCore: UInt32 = 0x636F7265
    /// 'cnte' — count elements.
    static let idCountElements: UInt32 = 0x636E7465
    /// 'clos' — close.
    static let idClose: UInt32 = 0x636C6F73
    /// 'kocl' — the count-elements keyword parameter (class to count).
    static let keywordKocl: UInt32 = 0x6B6F636C
    /// 'cwin' — the window class.
    static let classWindow: UInt32 = 0x6377696E
    /// 'obj ' — the object-specifier descriptor type (wire form of
    /// `window 1`).
    static let typeObjectSpecifier: UInt32 = 0x6F626A20
    /// 'indx' — the enumerated index form (form of `window N`).
    static let formIndex: UInt32 = 0x696E6478

    /// errAEEventNotHandled (-1708, MacErrors.h): a valid standard-suite
    /// request this app doesn't handle. The header constant doesn't
    /// import into scope; literal-with-comment is house convention.
    static let notHandled: OSErr = -1708
    /// errAENoSuchObject (-1728, MacErrors.h): index outside 1...count.
    static let noSuchObject: OSErr = -1728
}

// MARK: - Window facts + the countable predicate (pure seam)

/// The window properties the countable predicate consults — a value type
/// so the predicate is testable without a window server.
struct ScriptingWindowFacts {
    let isVisible: Bool
    let isMiniaturized: Bool
    let hasSheetParent: Bool
    let isPanel: Bool
}

// MARK: - The standard-suite handler

/// The standard-suite handlers: core/'cnte' (count windows) and
/// core/'clos' (close window N). See the file header for wire formats,
/// registration choice, window semantics, and error codes.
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

    static func isCountable(_ facts: ScriptingWindowFacts) -> Bool {
        (facts.isVisible || facts.isMiniaturized)
            && !facts.hasSheetParent
            && !facts.isPanel
    }

    static func countableWindows(in windows: [NSWindow]) -> [NSWindow] {
        windows.filter { isCountable(facts(for: $0)) }
    }

    // MARK: Front-to-back ordering

    /// Orders candidates front-to-back via the window server's on-screen
    /// list (index 0 = frontmost), matched to NSWindow by windowNumber.
    /// If the server list is unavailable (nil), input order is returned
    /// unchanged — graceful degradation, never a crash.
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

    /// The pure ordering step (test seam): candidates in cgPosition go
    /// front-first (equal positions keep input order); the rest —
    /// minimized/off-screen windows, never frontmost — follow in input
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

    /// Parses an 'obj ' object specifier (the 'clos' directObject) into
    /// a 1-based window index.
    ///
    /// Wire shape: a 4-item list
    ///   [enum 'indx' (form), type 'cwin' (class), long N (value), null
    ///   (comparison)]. Only the index form of the window class is
    /// supported; anything else returns nil, which the caller maps to
    /// -1708.
    ///
    /// Reads use explicit desired types (file header): typeChar for the
    /// form, typeType for the class, typeSInt32 for the value. Item 4 is
    /// null on the wire and is not read.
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
    /// the ordered candidates. -1728 when the index names no window;
    /// otherwise performClose -> noErr. A vetoed close keeps the window
    /// and still reports noErr (file header).
    static func close(windowAt index: Int, among candidates: [NSWindow]) -> OSErr {
        guard index >= 1, index <= candidates.count else {
            return ScriptingStandardAE.noSuchObject
        }
        candidates[index - 1].performClose(nil)
        return 0 // noErr — the noErr constant imports as OSStatus (Int32); OSErr is Int16
    }

    // MARK: Wire entry points (the shapes the Carbon handlers call)

    /// Handles core/'cnte'. Supported request: kocl == 'cwin' AND a
    /// typeNull directObject (count all windows). Anything else returns
    /// -1708 — the event is consumed at the Carbon layer with a standard
    /// error. On success writes the count as typeSInt32 into the reply.
    static func handleCountElements(_ event: UnsafePointer<AppleEvent>,
                                    reply: UnsafeMutablePointer<AppleEvent>,
                                    windows: [NSWindow]) -> OSErr {
        // kocl — a 'type' descriptor; the typeType read yields the class
        // value itself.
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
        // directObject must be typeNull (count all). Coercion to typeNull
        // succeeds only for a null parameter (file header); a subset
        // specifier (`count windows whose ...`) or absent parameter -> -1708.
        var nullDesc = AEDesc()
        let nullErr = AEGetParamDesc(event, keyDirectObject, typeNull, &nullDesc)
        if nullErr == noErr { AEDisposeDesc(&nullDesc) }
        guard nullErr == noErr else {
            return ScriptingStandardAE.notHandled
        }
        let count = Int32(countableWindows(in: windows).count)
        var value = count
        let putErr = withUnsafePointer(to: &value) {
            AEPutParamPtr(reply, keyDirectObject, typeSInt32, $0, 4)
        }
        guard putErr == 0 else { return putErr }
        return 0 // noErr — see close(windowAt:among:) for the type note
    }

    /// Handles core/'clos'. Supported request: directObject is an 'obj '
    /// specifier with form 'indx' and class 'cwin' — the wire form of
    /// `close window N`. The parameter is copied as 'obj ' (identity for
    /// the real wire; list-to-'obj ' coercion doesn't exist on this
    /// host, so a non-'obj ' parameter fails here rather than
    /// misparsing). Parse failure -> -1708; index out of range -> -1728;
    /// otherwise performClose -> noErr (the standard close carries no
    /// data, reply untouched).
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

    /// The AEInstallEventHandler results, one per registered pair —
    /// [noErr, noErr] means both handlers are live. Test seam.
    static private(set) var installErrs: [OSErr] = []

    /// Guards against a double install: AEInstallEventHandler CHAINS
    /// handlers for the same (class, id) — a second registration would
    /// double-handle every event.
    private static var installed = false

    /// true when both registrations returned noErr.
    static var installSucceeded: Bool {
        installErrs.count == 2 && installErrs.allSatisfy { $0 == noErr }
    }

    /// Installs both standard-suite handlers with the Apple Event Manager
    /// — the third of three registration layers (file header, "why
    /// Carbon").
    static func install() {
        guard !installed else { return }
        // AEEventHandlerUPP imports as a plain C function-pointer type
        // whose signature matches the trampolines exactly, so the
        // conversion is direct. (unsafeBitCast of a Swift function VALUE
        // traps.)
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
        // Unreachable in practice — the AE Manager always passes both
        // descriptors. Defensive: leave the event unhandled rather than
        // fabricate a count.
        return ScriptingStandardAE.notHandled
    }
    return ScriptingStandardAEHandler.handleCountElements(
        theAppleEvent, reply: reply,
        windows: NSApplication.shared.windows)
}

/// The AEEventHandlerUPP-shaped entry for core/'clos': consumes the
/// event and answers noErr/-1728/-1708; the reply descriptor is
/// deliberately untouched (the standard close carries no data).
private func standardCloseHandler(_ theAppleEvent: UnsafePointer<AppleEvent>?,
                                  _ reply: UnsafeMutablePointer<AppleEvent>?,
                                  _ refcon: UnsafeMutableRawPointer?) -> Int16 {
    guard let theAppleEvent else {
        return ScriptingStandardAE.notHandled
    }
    return ScriptingStandardAEHandler.handleClose(
        theAppleEvent, windows: NSApplication.shared.windows)
}