//
//  ScriptingStandardAEHandlerTests.swift
//  LittleTorrentTests
//
//  Unit tests for the standard-suite Apple-event handlers (improvement
//  req 4). Like the dispatch-heal tests, the live AE transport can only
//  be exercised against a running app (the osascript gauntlet covers
//  that); what IS unit-testable here:
//
//    1. the countable-window predicate's truth table and its mapping from
//       live NSWindow state (pure facts seam);
//    2. the front-to-back ordering seam (pure cgPosition injection) and
//       the live server-list path (set-equality shape);
//    3. the specifier parse (form/class/shape rejection) and the
//       index-selection range contract;
//    4. the wire entry points end-to-end against SYNTHESIZED Apple events
//       that mirror the probe-verified wire formats byte for byte (see
//       AEWire below for the synthesis rules and their evidence);
//    5. the install path itself ran in THIS process at app launch
//       (testHostProcessHasStandardAEHandlerInstalledAtLaunch — the
//       hosted-test-process pin, cf. the heal's identical pin).
//
//  The tests never call install() — the test target is HOSTED (pbxproj
//  TEST_HOST = LittleTorrent.app), so the real app launched in this
//  process and ScriptingAppDelegate.applicationDidFinishLaunching
//  already installed the handlers here before any test runs (LT_SELFTEST
//  is unset on the test path). A second install would double-chain the
//  Carbon handlers anyway — the `installed` guard short-circuits it.
//
//  Wire-synthesis rules (all verified empirically during discovery; the
//  shipped reads match):
//   - 'type' and enum descriptors store the 4CC as a native-endian OSType
//     (pointer-to-UInt32 store). A typeType read yields the OSType value
//     ('cwin' == 0x6377696E); an enum's typeChar coercion yields the
//     4CC's ASCII byte order ('indx' reads back as 69 6E 64 78).
//   - Coercing a parameter to typeNull succeeds ONLY for a null parameter
//     (explicit null -> 0; list/'obj ' parameter -> -1700; absent ->
//     -1701).
//   - list-to-'obj ' coercion does not exist on this host (-1700), so
//     the 'clos' wire tests synthesize the plain-list stand-in (the parse
//     seam reads list structure identically) and assert the wire-level
//     rejection; the real 'obj ' wire is pinned by the gauntlet.
//   - Replies are raw mutable event descriptors (AECreateAppleEvent with
//     a typeNull target) — the handler writes the count with
//     AEPutParamPtr, and the test reads it back with AEGetParamPtr.
//

import XCTest
import AppKit
import Foundation
@testable import LittleTorrent

/// noErr as OSErr — the noErr constant imports as OSStatus (Int32) while
/// the AE handler results are OSErr (Int16); XCTAssertEqual's generic
/// parameter rejects the mix (same type-split the shipped file's
/// `return 0` sites document).
private let okErr: OSErr = 0

// MARK: - Wire-synthesis helpers

/// Synthesis of the probe-verified wire shapes (file header, "wire
/// synthesis rules"). Every descriptor here is built the way the real
/// sender builds it — byte order included.
private enum AEWire {

    /// A 'type' descriptor (typeType) holding the 4CC — stored as the
    /// native-endian OSType (verified: a typeType read yields the value
    /// back; an ASCII-byte store reads back byte-swapped).
    static func typeDescriptor(_ code: UInt32) -> NSAppleEventDescriptor {
        var value = code
        return withUnsafePointer(to: &value) {
            guard let d = NSAppleEventDescriptor(descriptorType: typeType,
                                                 bytes: $0, length: 4) else {
                preconditionFailure("type descriptor init failed")
            }
            return d
        }
    }

    /// An enum descriptor (type 'enum', 0x656E756D) holding the 4CC —
    /// native-endian store; the typeChar coercion yields ASCII order
    /// (verified: 'indx' reads back as bytes 69 6E 64 78).
    static func enumDescriptor(_ code: UInt32) -> NSAppleEventDescriptor {
        let enumType: UInt32 = 0x656E756D // 'enum'
        var value = code
        return withUnsafePointer(to: &value) {
            guard let d = NSAppleEventDescriptor(descriptorType: enumType,
                                                 bytes: $0, length: 4) else {
                preconditionFailure("enum descriptor init failed")
            }
            return d
        }
    }

    /// The 4-item object-specifier list osascript sends for `window N`:
    /// [enum form, type class, long index, null comparison]. Built as a
    /// plain list — the parse seam reads it identically to a real 'obj '
    /// copy (AECountItems/AEGetNthPtr are structure reads within lists).
    static func windowSpecifier(form: UInt32, cls: UInt32, index: Int32)
        -> NSAppleEventDescriptor {
        let spec = NSAppleEventDescriptor.list()
        spec.insert(enumDescriptor(form), at: 1)
        spec.insert(typeDescriptor(cls), at: 2)
        spec.insert(NSAppleEventDescriptor(int32: index), at: 3)
        spec.insert(NSAppleEventDescriptor.null(), at: 4)
        return spec
    }

    /// A malformed specifier: only 3 items (the comparison slot missing).
    static func malformedSpecifier() -> NSAppleEventDescriptor {
        let spec = NSAppleEventDescriptor.list()
        spec.insert(enumDescriptor(0x696E6478 /* 'indx' */), at: 1)
        spec.insert(typeDescriptor(0x6377696E /* 'cwin' */), at: 2)
        spec.insert(NSAppleEventDescriptor(int32: 7), at: 3)
        return spec
    }

    /// A raw mutable event descriptor for reply plumbing — AECreateAppleEvent
    /// with a typeNull target (verified: AEPutParamPtr/AEGetParamPtr
    /// round-trip on it).
    static func rawEvent(_ id: UInt32) -> AEDesc {
        var target = AEDesc()
        precondition(AECreateDesc(typeNull, nil, 0, &target) == noErr)
        var event = AEDesc()
        let err = AECreateAppleEvent(ScriptingStandardAE.eventClassCore, id,
                                     &target, -1 /* kAutoGenerateReturnID */,
                                     0 /* kAnyTransactionID */, &event)
        AEDisposeDesc(&target)
        precondition(err == noErr, "AECreateAppleEvent failed: \(err)")
        return event
    }

    /// A synthesized core-class event (the NSAppleEventDescriptor route —
    /// the same synthesis the selftests use for the LTor suite).
    static func event(_ id: UInt32) -> NSAppleEventDescriptor {
        NSAppleEventDescriptor.appleEvent(
            withEventClass: ScriptingStandardAE.eventClassCore, eventID: id,
            targetDescriptor: nil, returnID: -1, transactionID: 0)
    }

    /// A test window with the style mask the app's real windows carry —
    /// .closable matters: performClose DECLINES on a window without it
    /// (verified during discovery: titled-only window stays visible).
    ///
    /// `isReleasedWhenClosed = false` is the ARC discipline for a window
    /// the test retains locally: the property DEFAULTS to true, so
    /// close() would release the window AND the scope-end ARC release
    /// would release it again — an over-release the memory checker
    /// catches at scope end (observed: EXC_BAD_ACCESS in the
    /// post-scope pool pop). With the flag false, close() only takes
    /// the window off screen and ARC owns the single release.
    static func makeWindow() -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 120, height: 90),
                              styleMask: [.titled, .closable], backing: .buffered,
                              defer: false)
        window.isReleasedWhenClosed = false
        return window
    }

    /// Brief main-run-loop pump — lets the window server settle after
    /// orderFront so isVisible/windowNumber reflect the on-screen state.
    static func pump() {
        RunLoop.main.run(mode: .default,
                         before: Date().addingTimeInterval(0.05))
    }
}

final class ScriptingStandardAEHandlerTests: XCTestCase {

    // MARK: - Countable predicate

    func testCountablePredicateTruthTable() {
        func facts(_ vis: Bool, _ mini: Bool, _ sheet: Bool, _ panel: Bool)
            -> ScriptingWindowFacts {
            ScriptingWindowFacts(isVisible: vis, isMiniaturized: mini,
                                 hasSheetParent: sheet, isPanel: panel)
        }
        // On screen, normal — countable.
        XCTAssertTrue(
            ScriptingStandardAEHandler.isCountable(facts(true, false, false, false)),
            "a visible non-panel window is countable")
        // Minimized — still open — countable.
        XCTAssertTrue(
            ScriptingStandardAEHandler.isCountable(facts(false, true, false, false)),
            "a minimized window is still open — countable")
        // Hidden (ordered out, not minimized) — not an open window.
        XCTAssertFalse(
            ScriptingStandardAEHandler.isCountable(facts(false, false, false, false)),
            "an ordered-out window is not countable")
        // Sheet — belongs to its parent window, not countable on its own.
        XCTAssertFalse(
            ScriptingStandardAEHandler.isCountable(facts(true, false, true, false)),
            "a sheet is not a countable window")
        // Panel — auxiliary UI, not countable.
        XCTAssertFalse(
            ScriptingStandardAEHandler.isCountable(facts(true, false, false, true)),
            "an NSPanel is not a countable window")
        // Visible AND minimized — the disjunction holds either way.
        XCTAssertTrue(
            ScriptingStandardAEHandler.isCountable(facts(true, true, false, false)))
        // Every exclusion at once — not countable.
        XCTAssertFalse(
            ScriptingStandardAEHandler.isCountable(facts(false, false, true, true)),
            "hidden + sheet + panel — not countable")
    }

    func testFactsMappingFromLiveWindows() {
        let window = AEWire.makeWindow()
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 120, height: 90),
                            styleMask: [.titled, .closable], backing: .buffered,
                            defer: false)
        panel.isReleasedWhenClosed = false // ARC discipline — see makeWindow()
        defer { window.close(); panel.close() }

        // Never ordered in: invisible, not countable.
        let hiddenFacts = ScriptingStandardAEHandler.facts(for: window)
        XCTAssertFalse(hiddenFacts.isVisible)
        XCTAssertFalse(hiddenFacts.isPanel)
        XCTAssertFalse(hiddenFacts.hasSheetParent)
        XCTAssertFalse(ScriptingStandardAEHandler.isCountable(hiddenFacts),
                       "an invisible window is not countable")

        // Ordered front: visible and countable.
        window.orderFront(nil)
        AEWire.pump()
        let shownFacts = ScriptingStandardAEHandler.facts(for: window)
        XCTAssertTrue(shownFacts.isVisible)
        XCTAssertTrue(ScriptingStandardAEHandler.isCountable(shownFacts),
                      "a visible window is countable")

        // NSPanel: visible, but a panel is not a countable window.
        panel.orderFront(nil)
        AEWire.pump()
        let panelFacts = ScriptingStandardAEHandler.facts(for: panel)
        XCTAssertTrue(panelFacts.isVisible)
        XCTAssertTrue(panelFacts.isPanel)
        XCTAssertFalse(ScriptingStandardAEHandler.isCountable(panelFacts),
                       "an NSPanel is excluded by the isPanel clause")
    }

    // MARK: - Front-to-back ordering

    func testFrontToBackPureOrdering() {
        let a = AEWire.makeWindow()
        let b = AEWire.makeWindow()
        let c = AEWire.makeWindow()
        defer { a.close(); b.close(); c.close() }
        // Order each in so window numbers are assigned (the match key).
        a.orderFront(nil); b.orderFront(nil); c.orderFront(nil)
        AEWire.pump()

        // Input order (creation/NSApp.windows order): [a, b, c]. Server
        // positions: b frontmost (0), a second (1); c absent from the
        // on-screen list (minimized/off-screen — never frontmost).
        let ordered = ScriptingStandardAEHandler.frontToBack(
            [a, b, c], cgPosition: [b.windowNumber: 0, a.windowNumber: 1])
        XCTAssertEqual(ordered.map { $0.windowNumber },
                       [b.windowNumber, a.windowNumber, c.windowNumber],
                       "placed windows come first by server position; the unplaced one follows in input order")

        // Empty position map: input order preserved (the documented
        // degradation shape — never a crash, never a reorder).
        let unchanged = ScriptingStandardAEHandler.frontToBack([a, b, c], cgPosition: [:])
        XCTAssertEqual(unchanged.map { $0.windowNumber },
                       [a.windowNumber, b.windowNumber, c.windowNumber])
    }

    func testFrontToBackLiveReturnsExactlyTheCandidates() {
        let a = AEWire.makeWindow()
        let b = AEWire.makeWindow()
        let c = AEWire.makeWindow()
        defer { a.close(); b.close(); c.close() }
        a.orderFront(nil); b.orderFront(nil); c.orderFront(nil)
        AEWire.pump()

        // The live path queries the window server. Asserting the SET is
        // deterministic; the exact order is pinned by the pure test above
        // and end-to-end by the gauntlet (asserting live order here would
        // couple the test to window-server timing).
        let result = ScriptingStandardAEHandler.frontToBack([a, b, c])
        XCTAssertEqual(result.count, 3, "every candidate is returned")
        XCTAssertEqual(Set(result.map { $0.windowNumber }),
                       Set([a.windowNumber, b.windowNumber, c.windowNumber]),
                       "the live path returns exactly the candidate windows")
    }

    // MARK: - 'cnte' wire entry

    func testCountElementsCountsWindowsAndReplies() throws {
        let event = AEWire.event(ScriptingStandardAE.idCountElements)
        event.setParam(AEWire.typeDescriptor(ScriptingStandardAE.classWindow),
                       forKeyword: ScriptingStandardAE.keywordKocl)
        event.setParam(NSAppleEventDescriptor.null(), forKeyword: keyDirectObject)
        guard let eventPtr = event.aeDesc else {
            XCTFail("synthesized event must expose its AEDesc")
            return
        }
        var reply = AEWire.rawEvent(ScriptingStandardAE.idCountElements)
        defer { AEDisposeDesc(&reply) }

        // Injected windows: one visible (countable) + one never ordered
        // in (not countable) — the count must be 1, not 2.
        let shown = AEWire.makeWindow()
        let hidden = AEWire.makeWindow()
        defer { shown.close(); hidden.close() }
        shown.orderFront(nil)
        AEWire.pump()

        let err = ScriptingStandardAEHandler.handleCountElements(
            eventPtr, reply: &reply, windows: [shown, hidden])
        XCTAssertEqual(err, okErr, "kocl 'cwin' + null directObject is the supported request")

        // The reply carries the count as a typeSInt32 directObject.
        var count: Int32 = 0
        var actual: Int = 0
        let readErr = withUnsafeMutablePointer(to: &count) {
            AEGetParamPtr(&reply, keyDirectObject, typeSInt32, nil, $0, 4, &actual)
        }
        XCTAssertEqual(readErr, okErr, "the reply must carry a directObject parameter")
        XCTAssertEqual(count, 1, "only the visible window is countable")
    }

    func testCountElementsRejectsForeignClass() {
        let event = AEWire.event(ScriptingStandardAE.idCountElements)
        // 'docu' (0x646F6375) — a class this app does not count.
        event.setParam(AEWire.typeDescriptor(0x646F6375),
                       forKeyword: ScriptingStandardAE.keywordKocl)
        event.setParam(NSAppleEventDescriptor.null(), forKeyword: keyDirectObject)
        guard let eventPtr = event.aeDesc else { XCTFail("no aeDesc"); return }
        var reply = AEWire.rawEvent(ScriptingStandardAE.idCountElements)
        defer { AEDisposeDesc(&reply) }

        let err = ScriptingStandardAEHandler.handleCountElements(
            eventPtr, reply: &reply, windows: [])
        XCTAssertEqual(err, -1708, "errAEEventNotHandled — only 'cwin' is supported")
    }

    func testCountElementsRejectsMissingKocl() {
        let event = AEWire.event(ScriptingStandardAE.idCountElements)
        event.setParam(NSAppleEventDescriptor.null(), forKeyword: keyDirectObject)
        // No kocl parameter at all — malformed for 'cnte'.
        guard let eventPtr = event.aeDesc else { XCTFail("no aeDesc"); return }
        var reply = AEWire.rawEvent(ScriptingStandardAE.idCountElements)
        defer { AEDisposeDesc(&reply) }

        let err = ScriptingStandardAEHandler.handleCountElements(
            eventPtr, reply: &reply, windows: [])
        XCTAssertEqual(err, -1708, "a 'cnte' without kocl is not handled")
    }

    func testCountElementsRejectsSubsetSpecifier() {
        let event = AEWire.event(ScriptingStandardAE.idCountElements)
        event.setParam(AEWire.typeDescriptor(ScriptingStandardAE.classWindow),
                       forKeyword: ScriptingStandardAE.keywordKocl)
        // A specifier instead of typeNull (`count (window 1)` shape):
        // subset counting is not supported -> clean rejection.
        event.setParam(AEWire.windowSpecifier(form: 0x696E6478 /* 'indx' */,
                                              cls: ScriptingStandardAE.classWindow,
                                              index: 1),
                       forKeyword: keyDirectObject)
        guard let eventPtr = event.aeDesc else { XCTFail("no aeDesc"); return }
        var reply = AEWire.rawEvent(ScriptingStandardAE.idCountElements)
        defer { AEDisposeDesc(&reply) }

        let err = ScriptingStandardAEHandler.handleCountElements(
            eventPtr, reply: &reply, windows: [])
        XCTAssertEqual(err, -1708, "subset counts are rejected, not miscounted")
    }

    func testCountElementsRejectsMissingDirectObject() {
        let event = AEWire.event(ScriptingStandardAE.idCountElements)
        event.setParam(AEWire.typeDescriptor(ScriptingStandardAE.classWindow),
                       forKeyword: ScriptingStandardAE.keywordKocl)
        // No directObject parameter at all (the real wire always carries
        // typeNull) — malformed -> clean rejection.
        guard let eventPtr = event.aeDesc else { XCTFail("no aeDesc"); return }
        var reply = AEWire.rawEvent(ScriptingStandardAE.idCountElements)
        defer { AEDisposeDesc(&reply) }

        let err = ScriptingStandardAEHandler.handleCountElements(
            eventPtr, reply: &reply, windows: [])
        XCTAssertEqual(err, -1708, "a 'cnte' without a directObject is not handled")
    }

    // MARK: - 'clos' wire entry + specifier parse

    func testCloseRejectsNonObjectSpecifier() {
        let event = AEWire.event(ScriptingStandardAE.idClose)
        // The plain-list stand-in: the real wire carries 'obj ', and
        // list-to-'obj ' coercion does not exist on this host — the wire
        // read must reject anything that is not an 'obj ' copy.
        event.setParam(AEWire.windowSpecifier(form: 0x696E6478 /* 'indx' */,
                                              cls: ScriptingStandardAE.classWindow,
                                              index: 1),
                       forKeyword: keyDirectObject)
        guard let eventPtr = event.aeDesc else { XCTFail("no aeDesc"); return }

        let err = ScriptingStandardAEHandler.handleClose(eventPtr, windows: [])
        XCTAssertEqual(err, -1708, "a non-'obj ' directObject is rejected, not misparsed")
    }

    func testParseWindowIndexAcceptsIndexForm() {
        let spec = AEWire.windowSpecifier(form: 0x696E6478 /* 'indx' */,
                                          cls: ScriptingStandardAE.classWindow,
                                          index: 7)
        guard let raw = spec.aeDesc else { XCTFail("no aeDesc"); return }
        XCTAssertEqual(ScriptingStandardAEHandler.parseWindowIndex(raw), 7,
                       "the index form of the window class parses to its 1-based index")
    }

    func testParseWindowIndexRejectsForeignForm() {
        // 'id  ' (0x69642020) — a window ID specifier, not an index.
        let spec = AEWire.windowSpecifier(form: 0x69642020,
                                          cls: ScriptingStandardAE.classWindow,
                                          index: 5)
        guard let raw = spec.aeDesc else { XCTFail("no aeDesc"); return }
        XCTAssertNil(ScriptingStandardAEHandler.parseWindowIndex(raw),
                     "only the index form ('indx') is supported")
    }

    func testParseWindowIndexRejectsForeignClass() {
        // 'docu' — a document specifier, not a window.
        let spec = AEWire.windowSpecifier(form: 0x696E6478 /* 'indx' */,
                                          cls: 0x646F6375 /* 'docu' */,
                                          index: 5)
        guard let raw = spec.aeDesc else { XCTFail("no aeDesc"); return }
        XCTAssertNil(ScriptingStandardAEHandler.parseWindowIndex(raw),
                     "only the window class ('cwin') is supported")
    }

    func testParseWindowIndexRejectsMalformedList() {
        let spec = AEWire.malformedSpecifier() // 3 items — no comparison slot
        guard let raw = spec.aeDesc else { XCTFail("no aeDesc"); return }
        XCTAssertNil(ScriptingStandardAEHandler.parseWindowIndex(raw),
                     "a specifier without the 4-item shape is malformed")
    }

    func testCloseWindowAtOutOfRangeReturnsNoSuchObject() {
        let window = AEWire.makeWindow()
        defer { window.close() }
        window.orderFront(nil)
        AEWire.pump()

        for index in [0, -1, 99] {
            let err = ScriptingStandardAEHandler.close(windowAt: index, among: [window])
            XCTAssertEqual(err, -1728, "errAENoSuchObject for index \(index)")
        }
        XCTAssertTrue(window.isVisible, "a rejected index must not close anything")
    }

    func testCloseCompositionOrdersFrontToBackThenSelects() {
        let a = AEWire.makeWindow()
        let b = AEWire.makeWindow()
        let c = AEWire.makeWindow()
        defer { a.close(); b.close(); c.close() }
        a.orderFront(nil); b.orderFront(nil); c.orderFront(nil)
        AEWire.pump()

        // Input order [a, b, c]; server positions: b frontmost (0), a
        // second (1); c off-screen. `close window 1` must close b — the
        // FRONTMOST window — not a (first in creation order).
        let ordered = ScriptingStandardAEHandler.frontToBack(
            [a, b, c], cgPosition: [b.windowNumber: 0, a.windowNumber: 1])
        let err = ScriptingStandardAEHandler.close(windowAt: 1, among: ordered)
        XCTAssertEqual(err, okErr)
        XCTAssertFalse(b.isVisible, "window 1 is the frontmost window (b)")
        XCTAssertTrue(a.isVisible, "the other windows stay open")
        XCTAssertTrue(c.isVisible)
    }

    // MARK: - Host-process install (positive control)

    func testHostProcessHasStandardAEHandlerInstalledAtLaunch() {
        // The test target is hosted: the real app launched in this process
        // before any test ran, and ScriptingAppDelegate's
        // applicationDidFinishLaunching fired there (LT_SELFTEST unset),
        // calling ScriptingStandardAEHandler.install(). installErrs is
        // assigned only inside install(), from the two
        // AEInstallEventHandler results — [noErr, noErr] proves both
        // registrations (core/'cnte' and core/'clos') are live in this
        // process. This is the ONLY test that exercises the install path:
        // a misspelled event-class/id constant or a trapped UPP conversion
        // would make the production install fail while every seam test
        // above still passes, because the seam tests never call install.
        //
        // Ordering-safe: no test mutates installErrs (the seam tests use
        // injected window lists, not the registration), so this assertion
        // sees the launch-time value regardless of when it runs.
        XCTAssertEqual(ScriptingStandardAEHandler.installErrs, [okErr, okErr],
                       "both standard-suite handlers must be installed at app launch "
                       + "(ScriptingAppDelegate.applicationDidFinishLaunching -> install)")
        XCTAssertTrue(ScriptingStandardAEHandler.installSucceeded)
    }
}