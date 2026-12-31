import XCTest
@testable import LittleTorrent

// ".part" naming logic. The real-engine behavior (renames actually moving
// files, completion rename-back, resume data) needs real libtorrent.
// Pinned: the suffix goes after the extension, plan() is idempotent, a
// natively-"x.part" file is never touched, and mismatched inputs yield an
// empty plan.

final class PartFileNamingTests: XCTestCase {

    // MARK: - Naming rule

    func testPartialNameAppendsSuffixAfterExtension() {
        XCTAssertEqual(PartFileNaming.partialName(forPath: "file.mkv"), "file.mkv.part")
        XCTAssertEqual(PartFileNaming.partialName(forPath: "photo.JPG"), "photo.JPG.part")
    }

    func testPartialNameKeepsDirectoryComponents() {
        XCTAssertEqual(PartFileNaming.partialName(forPath: "dir/notes.txt"), "dir/notes.txt.part")
        XCTAssertEqual(
            PartFileNaming.partialName(forPath: "a/b/c/file.mkv"), "a/b/c/file.mkv.part")
    }

    func testPartialNameHandlesExtensionlessAndDottedNames() {
        XCTAssertEqual(PartFileNaming.partialName(forPath: "README"), "README.part")
        XCTAssertEqual(PartFileNaming.partialName(forPath: "archive.tar.gz"), "archive.tar.gz.part")
        // Only the leaf is suffixed; an interior ".part" is not special.
        XCTAssertEqual(PartFileNaming.partialName(forPath: ".part/file"), ".part/file.part")
    }

    // MARK: - Completion predicate

    func testIsCompleteOnlyForFinishedAndSeeding() {
        // state_t finished = 4, seeding = 5 — the ABI-2 values the bridge's
        // stateRaw carries.
        XCTAssertTrue(PartFileNaming.isComplete(stateRaw: 4))
        XCTAssertTrue(PartFileNaming.isComplete(stateRaw: 5))
        XCTAssertFalse(PartFileNaming.isComplete(stateRaw: 1))
        XCTAssertFalse(PartFileNaming.isComplete(stateRaw: 2))
        XCTAssertFalse(PartFileNaming.isComplete(stateRaw: 3))
        XCTAssertFalse(PartFileNaming.isComplete(stateRaw: 7))
        XCTAssertFalse(PartFileNaming.isComplete(stateRaw: 0))
        XCTAssertFalse(PartFileNaming.isComplete(stateRaw: 99))
    }

    // MARK: - plan: apply

    func testPlanSuffixesEveryFileWhileIncomplete() {
        let plan = PartFileNaming.plan(
            originalNames: ["movie.mkv", "sample/sample.txt"],
            currentNames: ["movie.mkv", "sample/sample.txt"],
            complete: false)
        XCTAssertEqual(plan.map { $0.index }, [0, 1])
        XCTAssertEqual(plan.map { $0.newName }, ["movie.mkv.part", "sample/sample.txt.part"])
    }

    func testPlanIsIdempotentOnceSuffixApplied() {
        let first = PartFileNaming.plan(
            originalNames: ["movie.mkv"],
            currentNames: ["movie.mkv"],
            complete: false)
        XCTAssertEqual(first.map { $0.newName }, ["movie.mkv.part"])
        let second = PartFileNaming.plan(
            originalNames: ["movie.mkv"],
            currentNames: ["movie.mkv.part"],
            complete: false)
        XCTAssertTrue(second.isEmpty)
    }

    // MARK: - plan: strip

    func testPlanStripsSuffixAtCompletion() {
        let plan = PartFileNaming.plan(
            originalNames: ["movie.mkv", "dir/file.txt"],
            currentNames: ["movie.mkv.part", "dir/file.txt.part"],
            complete: true)
        XCTAssertEqual(plan.map { $0.index }, [0, 1])
        XCTAssertEqual(plan.map { $0.newName }, ["movie.mkv", "dir/file.txt"])
    }

    func testPlanStripsIsIdempotentAndPartialStripsNothing() {
        XCTAssertTrue(PartFileNaming.plan(
            originalNames: ["movie.mkv"],
            currentNames: ["movie.mkv"],
            complete: true).isEmpty)
        // Incomplete + already stripped (user renamed it back) re-plans to
        // the ".part" name: the rule keys on current != expected.
        let plan = PartFileNaming.plan(
            originalNames: ["movie.mkv"],
            currentNames: ["movie.mkv"],
            complete: false)
        XCTAssertEqual(plan.map { $0.newName }, ["movie.mkv.part"])
    }

    // MARK: - plan: native ".part" files and foreign renames

    func testPlanNeverTouchesNativelyPartialFiles() {
        // A canonically-"x.part" file gets no double suffix and no strip.
        XCTAssertTrue(PartFileNaming.plan(
            originalNames: ["x.part"],
            currentNames: ["x.part"],
            complete: false).isEmpty)
        XCTAssertTrue(PartFileNaming.plan(
            originalNames: ["x.part"],
            currentNames: ["x.part"],
            complete: true).isEmpty)
    }

    func testPlanForeignNameIsReplannedToExpectedNotLeftAlone() {
        // A foreign rename re-plans to the expected ".part" name; libtorrent
        // refuses renames onto existing targets, so this is an honest
        // attempt-and-report.
        let plan = PartFileNaming.plan(
            originalNames: ["movie.mkv"],
            currentNames: ["user-renamed.mkv"],
            complete: false)
        XCTAssertEqual(plan.map { $0.newName }, ["movie.mkv.part"])
        // At completion a foreign name is never stripped.
        XCTAssertTrue(PartFileNaming.plan(
            originalNames: ["movie.mkv"],
            currentNames: ["user-renamed.mkv"],
            complete: true).isEmpty)
    }

    // MARK: - plan: defensive inputs

    func testPlanWithMismatchedCountsIsEmpty() {
        XCTAssertTrue(PartFileNaming.plan(
            originalNames: ["a", "b"],
            currentNames: ["a"],
            complete: false).isEmpty)
        XCTAssertTrue(PartFileNaming.plan(
            originalNames: [],
            currentNames: [],
            complete: false).isEmpty)
    }

    // MARK: - round-trip

    func testApplyThenStripRoundTrips() {
        let originals = ["movie.mkv", "sample/sample.txt", "README"]
        let partials = originals.map { PartFileNaming.partialName(forPath: $0) }
        let applied = PartFileNaming.plan(
            originalNames: originals, currentNames: originals, complete: false)
        XCTAssertEqual(applied.map { $0.newName }, partials)
        let stripped = PartFileNaming.plan(
            originalNames: originals, currentNames: partials, complete: true)
        XCTAssertEqual(stripped.map { $0.newName }, originals)
    }
}