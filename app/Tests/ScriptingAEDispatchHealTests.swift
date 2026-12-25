//
//  ScriptingAEDispatchHealTests.swift
//  LittleTorrentTests
//
//  Unit tests for the fall-through AppleEvent dispatch heal (improvement
//  req 3). The live AE transport can only be exercised against a running
//  app (the osascript gauntlet covers that); what IS unit-testable is the
//  wrapper contract of ScriptingAEDispatchHeal:
//
//    1. the wrapper calls the ORIGINAL dispatch implementation (captured
//       before the method exchange) exactly once, passing through the
//       event/reply/refCon pointers and returning its OSErr verbatim;
//    2. the heal action (re-assertion of AE handler registration) runs
//       exactly once AFTER the original dispatch completes — including on
//       the rejection path (-1708/-1728) that triggers the poison;
//    3. the selector the wrapper passes to the original IMP is spelled
//       exactly as the SDK declares it (a misspelling would silently
//       misroute in the live app);
//    4. the install path itself ran in THIS process at app launch: both
//       class_getInstanceMethod lookups succeeded and the original
//       dispatch IMP was captured (testHostProcessHasHealInstalledAtLaunch).
//
//  The tests never call installDispatchHeal() — and they don't need to:
//  the test target is HOSTED (pbxproj TEST_HOST = LittleTorrent.app), so
//  the real app launches in this process and
//  ScriptingAppDelegate.applicationDidFinishLaunching already installed
//  the heal here before any test runs (LT_SELFTEST is unset on the test
//  path). A second install would be a no-op anyway — the `installed`
//  guard short-circuits it. Instead the seam tests set the internal
//  statics (capturedOriginalIMP / healAction) directly and invoke the
//  wrapper as a plain method; testHostProcessHasHealInstalledAtLaunch
//  pins the install path itself, which the seam tests cannot reach.
//

import XCTest
import Foundation
@testable import LittleTorrent

// MARK: - Fake "original implementation" harness

/// Records what the fake original dispatch implementation observed, and
/// whether the pointers/refCon it received match what the test passed in.
private final class FakeDispatchBox {
    static let shared = FakeDispatchBox()

    var dispatchCalls = 0
    var healCalls = 0
    var order: [String] = []

    var lastReceiver: AnyObject?
    var lastSelector: Selector?

    /// Expected arguments (compared with == inside the fake; nothing is
    /// ever dereferenced — the buffers are raw allocations).
    var expectedEvent: UnsafePointer<AppleEvent>?
    var expectedReply: UnsafeMutablePointer<AppleEvent>?
    var expectedRefCon: UnsafeRawPointer?

    var eventMatched = false
    var replyMatched = false
    var refConMatched = false

    /// Value the fake original dispatch returns (the "OSErr").
    var returnValue: Int16 = 42

    func reset() {
        dispatchCalls = 0
        healCalls = 0
        order.removeAll()
        lastReceiver = nil
        lastSelector = nil
        expectedEvent = nil
        expectedReply = nil
        expectedRefCon = nil
        eventMatched = false
        replyMatched = false
        refConMatched = false
        returnValue = 42
    }
}

/// Stand-in for the original `dispatchRawAppleEvent:withRawReply:handlerRefCon:`
/// IMP. Records its arguments and returns a fixed OSErr. Never dereferences
/// the event/reply pointers, so the tests can pass raw allocated buffers.
private let fakeDispatch: @convention(c) (
    AnyObject,
    Selector,
    UnsafePointer<AppleEvent>,
    UnsafeMutablePointer<AppleEvent>,
    UnsafeRawPointer?
) -> Int16 = { receiver, selector, event, reply, refCon in
    let box = FakeDispatchBox.shared
    box.dispatchCalls += 1
    box.order.append("dispatch")
    box.lastReceiver = receiver
    box.lastSelector = selector
    box.eventMatched = (box.expectedEvent == event)
    box.replyMatched = (box.expectedReply == reply)
    box.refConMatched = (box.expectedRefCon == refCon)
    return box.returnValue
}

/// Swift has no assignment conversion from UnsafeMutablePointer to
/// UnsafePointer (only at call-argument position), so tests route the
/// expected event pointer through here to store it in the box.
private func asConst<T>(_ p: UnsafeMutablePointer<T>,
                        _ body: (UnsafePointer<T>) -> Void) {
    body(p)
}

final class ScriptingAEDispatchHealTests: XCTestCase {

    private let dispatchSelectorName =
        "dispatchRawAppleEvent:withRawReply:handlerRefCon:"

    override func setUp() {
        super.setUp()
        FakeDispatchBox.shared.reset()
    }

    // MARK: - Wrapper contract

    func testWrapperCallsOriginalDispatchThenHeals() throws {
        let savedIMP = ScriptingAEDispatchHeal.capturedOriginalIMP
        let savedHeal = ScriptingAEDispatchHeal.healAction
        defer {
            ScriptingAEDispatchHeal.capturedOriginalIMP = savedIMP
            ScriptingAEDispatchHeal.healAction = savedHeal
        }

        ScriptingAEDispatchHeal.capturedOriginalIMP =
            unsafeBitCast(fakeDispatch, to: IMP.self)
        ScriptingAEDispatchHeal.healAction = {
            let box = FakeDispatchBox.shared
            box.healCalls += 1
            box.order.append("heal")
        }

        // Raw buffers sized for AEDesc; the fake never dereferences them.
        let eventBuf = UnsafeMutableRawPointer.allocate(
            byteCount: MemoryLayout<AppleEvent>.stride,
            alignment: MemoryLayout<AppleEvent>.alignment)
        let replyBuf = UnsafeMutableRawPointer.allocate(
            byteCount: MemoryLayout<AppleEvent>.stride,
            alignment: MemoryLayout<AppleEvent>.alignment)
        defer {
            eventBuf.deallocate()
            replyBuf.deallocate()
        }
        let eventPtr = eventBuf.assumingMemoryBound(to: AppleEvent.self)
        let replyPtr = replyBuf.assumingMemoryBound(to: AppleEvent.self)

        let box = FakeDispatchBox.shared
        asConst(eventPtr) { box.expectedEvent = $0 }
        box.expectedReply = replyPtr
        box.expectedRefCon = nil

        let healer = ScriptingAEDispatchHeal()
        let result = healer.dispatchRawAppleEvent(
            eventPtr, withRawReply: replyPtr, handlerRefCon: nil)

        XCTAssertEqual(result, 42, "wrapper must return the original OSErr verbatim")
        XCTAssertEqual(box.dispatchCalls, 1)
        XCTAssertEqual(box.healCalls, 1)
        XCTAssertEqual(box.order, ["dispatch", "heal"],
                       "heal must run only AFTER dispatch completes")

        // Receiver is the NSAppleEventManager instance the method was
        // exchanged onto — in the test that is the healer object itself.
        XCTAssertTrue(box.lastReceiver === healer)
        XCTAssertEqual(box.lastSelector,
                       NSSelectorFromString(dispatchSelectorName))
        XCTAssertTrue(box.eventMatched, "event pointer must pass through unchanged")
        XCTAssertTrue(box.replyMatched, "reply pointer must pass through unchanged")
        XCTAssertTrue(box.refConMatched, "nil refCon must pass through unchanged")
    }

    func testWrapperPassesRefConThrough() throws {
        let savedIMP = ScriptingAEDispatchHeal.capturedOriginalIMP
        let savedHeal = ScriptingAEDispatchHeal.healAction
        defer {
            ScriptingAEDispatchHeal.capturedOriginalIMP = savedIMP
            ScriptingAEDispatchHeal.healAction = savedHeal
        }

        ScriptingAEDispatchHeal.capturedOriginalIMP =
            unsafeBitCast(fakeDispatch, to: IMP.self)
        ScriptingAEDispatchHeal.healAction = {}

        let sentinel = UnsafeRawPointer(bitPattern: 0xDEADBEEF)! // never dereferenced
        let eventBuf = UnsafeMutableRawPointer.allocate(
            byteCount: MemoryLayout<AppleEvent>.stride,
            alignment: MemoryLayout<AppleEvent>.alignment)
        let replyBuf = UnsafeMutableRawPointer.allocate(
            byteCount: MemoryLayout<AppleEvent>.stride,
            alignment: MemoryLayout<AppleEvent>.alignment)
        defer {
            eventBuf.deallocate()
            replyBuf.deallocate()
        }
        let eventPtr = eventBuf.assumingMemoryBound(to: AppleEvent.self)
        let replyPtr = replyBuf.assumingMemoryBound(to: AppleEvent.self)

        let box = FakeDispatchBox.shared
        asConst(eventPtr) { box.expectedEvent = $0 }
        box.expectedReply = replyPtr
        box.expectedRefCon = sentinel

        let healer = ScriptingAEDispatchHeal()
        let result = healer.dispatchRawAppleEvent(
            eventPtr, withRawReply: replyPtr, handlerRefCon: sentinel)

        XCTAssertEqual(result, 42)
        XCTAssertEqual(box.dispatchCalls, 1)
        XCTAssertTrue(box.refConMatched, "refCon must pass through unchanged")
    }

    func testWrapperPropagatesNonZeroOSErrAndStillHeals() throws {
        let savedIMP = ScriptingAEDispatchHeal.capturedOriginalIMP
        let savedHeal = ScriptingAEDispatchHeal.healAction
        defer {
            ScriptingAEDispatchHeal.capturedOriginalIMP = savedIMP
            ScriptingAEDispatchHeal.healAction = savedHeal
        }

        ScriptingAEDispatchHeal.capturedOriginalIMP =
            unsafeBitCast(fakeDispatch, to: IMP.self)
        ScriptingAEDispatchHeal.healAction = {
            let box = FakeDispatchBox.shared
            box.healCalls += 1
            box.order.append("heal")
        }
        FakeDispatchBox.shared.returnValue = -1708 // errAEEventNotHandled

        let eventBuf = UnsafeMutableRawPointer.allocate(
            byteCount: MemoryLayout<AppleEvent>.stride,
            alignment: MemoryLayout<AppleEvent>.alignment)
        let replyBuf = UnsafeMutableRawPointer.allocate(
            byteCount: MemoryLayout<AppleEvent>.stride,
            alignment: MemoryLayout<AppleEvent>.alignment)
        defer {
            eventBuf.deallocate()
            replyBuf.deallocate()
        }

        let healer = ScriptingAEDispatchHeal()
        let result = healer.dispatchRawAppleEvent(
            eventBuf.assumingMemoryBound(to: AppleEvent.self),
            withRawReply: replyBuf.assumingMemoryBound(to: AppleEvent.self),
            handlerRefCon: nil)

        XCTAssertEqual(result, -1708,
                       "rejection OSErr must reach the sender unchanged")
        XCTAssertEqual(FakeDispatchBox.shared.healCalls, 1,
                       "heal must still run on the rejection path — that is exactly the path that poisons")
    }

    // MARK: - Selector spelling

    func testDispatchSelectorResolvesOnNSAppleEventManager() {
        // The SDK declares:
        //   - (OSErr)dispatchRawAppleEvent:(const AppleEvent *)theAppleEvent
        //                    withRawReply:(AppleEvent *)theReply
        //                    handlerRefCon:(SRefCon)handlerRefCon;
        // installDispatchHeal looks the method up via this exact spelling;
        // a mismatch would make the install silently no-op in production.
        XCTAssertNotNil(
            class_getInstanceMethod(NSAppleEventManager.self,
                                    NSSelectorFromString(dispatchSelectorName)),
            "NSAppleEventManager must implement \(dispatchSelectorName)")
    }

    // MARK: - Host-process install (positive control)

    func testHostProcessHasHealInstalledAtLaunch() {
        // The test target is hosted: the real app launched in this process
        // before any test ran, and ScriptingAppDelegate's
        // applicationDidFinishLaunching fired there (LT_SELFTEST unset),
        // calling installDispatchHeal(). capturedOriginalIMP is assigned
        // only inside installDispatchHeal, immediately before the method
        // exchange — so a non-nil value proves the whole install path ran:
        // both class_getInstanceMethod lookups succeeded (the dispatch
        // selector literal AND the wrapper selector both resolved) and the
        // original IMP was captured. This is the ONLY test that exercises
        // the install path: a misspelled selector literal in
        // installDispatchHeal would make the production install a silent
        // no-op (the app runs with pre-fix behavior) while every seam test
        // above still passes, because the seam tests never call install.
        //
        // Ordering-safe: the seam tests save and restore this static, so
        // this assertion sees the launch-time value regardless of when it
        // runs; if the launch-time install had failed, the saved value is
        // nil and this test fails — which is exactly the drift it pins.
        XCTAssertNotNil(
            ScriptingAEDispatchHeal.capturedOriginalIMP,
            "the hosted test process must have the dispatch heal installed "
            + "at app launch (ScriptingAppDelegate.applicationDidFinishLaunching "
            + "-> installDispatchHeal)")
    }
}