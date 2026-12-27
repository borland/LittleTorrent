//
//  ScriptingAEDispatchHealTests.swift
//  LittleTorrentTests
//
//  Unit tests for the fall-through AppleEvent dispatch heal. The live AE
//  transport can only be exercised against a running app (live osascript
//  runs cover that); what IS unit-testable is the wrapper contract:
//
//    1. the wrapper calls the ORIGINAL dispatch implementation (captured
//       before the method exchange) exactly once, passing through the
//       event/reply/refCon pointers and returning its OSErr verbatim;
//    2. the heal action runs exactly once AFTER the original dispatch
//       completes — including on the rejection path (-1708/-1728) that
//       triggers the poison;
//    3. the selector the wrapper passes to the original IMP is spelled
//       exactly as the SDK declares it (a misspelling would silently
//       misroute in the live app);
//    4. the install path ran in THIS process at app launch
//       (testHostProcessHasHealInstalledAtLaunch).
//
//  The tests never call installDispatchHeal(): the target is HOSTED, so
//  the real app launched in this process and applicationDidFinishLaunching
//  already installed the heal before any test runs (a second install
//  would no-op behind the `installed` guard anyway). The seam tests set
//  the internal statics directly and invoke the wrapper as a plain
//  method.
//

import XCTest
import Foundation
@testable import LittleTorrent

// MARK: - Fake "original implementation" harness

private final class FakeDispatchBox {
    static let shared = FakeDispatchBox()

    var dispatchCalls = 0
    var healCalls = 0
    var order: [String] = []

    var lastReceiver: AnyObject?
    var lastSelector: Selector?

    /// Compared with == — nothing is dereferenced; the buffers are raw
    /// allocations.
    var expectedEvent: UnsafePointer<AppleEvent>?
    var expectedReply: UnsafeMutablePointer<AppleEvent>?
    var expectedRefCon: UnsafeRawPointer?

    var eventMatched = false
    var replyMatched = false
    var refConMatched = false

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

/// Stand-in for the original dispatch IMP — records its arguments,
/// returns a fixed OSErr. Never dereferences the pointers, so the tests
/// can pass raw allocations.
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
/// UnsafePointer (only at call-argument position), so this routes the
/// expected event pointer into the box.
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

        // In production the receiver is the NSAppleEventManager instance
        // the method was exchanged onto; in the test it's the healer.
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
        // installDispatchHeal looks the method up via this exact SDK
        // spelling; a mismatch would make the install silently no-op in
        // production.
        XCTAssertNotNil(
            class_getInstanceMethod(NSAppleEventManager.self,
                                    NSSelectorFromString(dispatchSelectorName)),
            "NSAppleEventManager must implement \(dispatchSelectorName)")
    }

    // MARK: - Host-process install (positive control)

    func testHostProcessHasHealInstalledAtLaunch() {
        // capturedOriginalIMP is assigned only inside installDispatchHeal,
        // right before the method exchange — so non-nil proves the whole
        // install path ran at launch. This is the ONLY test that
        // exercises install: a misspelled selector literal would make the
        // production install a silent no-op while every seam test above
        // still passes.
        //
        // Ordering-safe: the seam tests save and restore this static, so
        // this sees the launch-time value whenever it runs.
        XCTAssertNotNil(
            ScriptingAEDispatchHeal.capturedOriginalIMP,
            "the hosted test process must have the dispatch heal installed "
            + "at app launch (ScriptingAppDelegate.applicationDidFinishLaunching "
            + "-> installDispatchHeal)")
    }
}