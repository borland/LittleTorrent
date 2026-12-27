import XCTest
@testable import LittleTorrent

// ".part" partial-file naming — the pure-logic half. The real-engine half
// (the rename primitive actually moving files, the completion rename-back
// firing, resume data carrying the renames) lives in the `addremove` and
// `resume` selftest legs, because only those run real libtorrent.
//
// Pinned: the NAMING RULE (".part" appended AFTER the extension, directory
// components kept); the COMPLETION PREDICATE (state_t {finished=4,
// seeding=5} only); IDEMPOTENCE (feeding plan() the state its own output
// produced is a no-op — an already-renamed name is not renamed again); the
// NATIVE-PART guard (a torrent file canonically named "x.part" is never
// suffixed and never stripped — the strip keys on the expected name this
// rule created); and the mismatched-inputs guard (defensive empty plan).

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
        // Only the LEAF is suffixed — an interior ".part" is not special.
        XCTAssertEqual(PartFileNaming.partialName(forPath: ".part/file"), ".part/file.part")
    }

    // MARK: - Completion predicate

    func testIsCompleteOnlyForFinishedAndSeeding() {
        // state_t finished = 4, seeding = 5 — the ABI-2 set the bridge's
        // stateRaw carries.
        XCTAssertTrue(PartFileNaming.isComplete(stateRaw: 4))
        XCTAssertTrue(PartFileNaming.isComplete(stateRaw: 5))
        // checking_files=1, downloading_metadata=2, downloading=3,
        // checking_resume_data=7 — and any out-of-set value: incomplete.
        XCTAssertFalse(PartFileNaming.isComplete(stateRaw: 1))
        XCTAssertFalse(PartFileNaming.isComplete(stateRaw: 2))
        XCTAssertFalse(PartFileNaming.isComplete(stateRaw: 3))
        XCTAssertFalse(PartFileNaming.isComplete(stateRaw: 7))
        XCTAssertFalse(PartFileNaming.isComplete(stateRaw: 0))
        XCTAssertFalse(PartFileNaming.isComplete(stateRaw: 99))
    }

    // MARK: - Plan: apply direction (incomplete torrent)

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

    // MARK: - Plan: strip direction (complete torrent)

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
        // Incomplete + already stripped (e.g. the user renamed it back):
        // re-planned to the ".part" name — the apply rule keys on
        // current != expected, never on "has a suffix".
        let plan = PartFileNaming.plan(
            originalNames: ["movie.mkv"],
            currentNames: ["movie.mkv"],
            complete: false)
        XCTAssertEqual(plan.map { $0.newName }, ["movie.mkv.part"])
    }

    // MARK: - Plan: native ".part" files and foreign renames

    func testPlanNeverTouchesNativelyPartialFiles() {
        // A torrent file canonically named "x.part" is natively partial:
        // no double suffix while incomplete, no strip at completion.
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
        // Renamed from outside this rule: re-planned to the expected
        // ".part" name. libtorrent refuses renames onto existing targets
        // (storage_utils.cpp file_exists guard), so this is the honest
        // attempt-and-report behavior.
        let plan = PartFileNaming.plan(
            originalNames: ["movie.mkv"],
            currentNames: ["user-renamed.mkv"],
            complete: false)
        XCTAssertEqual(plan.map { $0.newName }, ["movie.mkv.part"])
        // ...and at completion a foreign name is never stripped (strip keys
        // on current == expected only).
        XCTAssertTrue(PartFileNaming.plan(
            originalNames: ["movie.mkv"],
            currentNames: ["user-renamed.mkv"],
            complete: true).isEmpty)
    }

    // MARK: - Plan: defensive inputs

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

    // MARK: - Round-trip: apply-then-strip returns to canonical names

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