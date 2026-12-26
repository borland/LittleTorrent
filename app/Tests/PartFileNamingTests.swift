import XCTest
@testable import LittleTorrent

// ".part" partial-file naming (Enhancement, 2026-12-27) — the pure-logic
// half pinned here; the real-engine half (the rename primitive actually
// moving files, the completion rename-back actually firing, resume data
// actually carrying the renames) lives in the `addremove` and `resume`
// selftest legs, because only those run the real libtorrent.
//
// What is pinned:
//  - the NAMING RULE: ".part" appended AFTER the extension, directories kept
//    (file.mkv -> file.mkv.part; dir/notes.txt -> dir/notes.txt.part);
//  - the COMPLETION PREDICATE: state_t {finished=4, seeding=5} only — every
//    other state (including checking_resume_data=7 and downloading=3) is
//    incomplete;
//  - the PLAN's four rules and its IDEMPOTENCE: feeding plan() the state its
//    own output produced is a no-op (an already-renamed name is NOT renamed
//    again — the plan comes back empty, which is the documented "no-op"
//    answer, not an error);
//  - the NATIVE-PART guard: a torrent file whose canonical name already ends
//    in ".part" is never suffixed and never stripped (the strip is keyed on
//    the expected ".part" name this rule created, so a complete file
//    legitimately named "x.part" is left alone);
//  - the mismatched-inputs guard (defensive empty plan).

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
        // state_t finished = 4, seeding = 5 (the ABI-2 set the bridge's
        // stateRaw carries).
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
        // The documented idempotence: the state the plan's own output produces
        // plans NOTHING (renaming an already-renamed name is a no-op, not an
        // error — the plan is simply empty).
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
        // Already back at the canonical name + complete: no-op.
        XCTAssertTrue(PartFileNaming.plan(
            originalNames: ["movie.mkv"],
            currentNames: ["movie.mkv"],
            complete: true).isEmpty)
        // Incomplete + already stripped (a foreign state, e.g. the user
        // renamed it back): re-planned to the ".part" name — the apply rule
        // keys on current != expected, never on "has a suffix".
        let plan = PartFileNaming.plan(
            originalNames: ["movie.mkv"],
            currentNames: ["movie.mkv"],
            complete: false)
        XCTAssertEqual(plan.map { $0.newName }, ["movie.mkv.part"])
    }

    // MARK: - Plan: native ".part" files and foreign renames

    func testPlanNeverTouchesNativelyPartialFiles() {
        // A torrent file canonically named "x.part" is natively partial:
        // incomplete -> NOT suffixed again (no "x.part.part"),
        // complete -> NOT stripped (its canonical name legitimately ends in
        // ".part"; stripping is keyed on the expected name THIS rule created).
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
        // A file whose current name is neither canonical nor expected (a
        // rename from outside this rule): the apply rule re-plans it to the
        // expected ".part" name. libtorrent refuses the rename when the
        // target exists (storage_utils.cpp file_exists guard), so this is the
        // honest attempt-and-report behavior, documented in the plan's rules.
        let plan = PartFileNaming.plan(
            originalNames: ["movie.mkv"],
            currentNames: ["user-renamed.mkv"],
            complete: false)
        XCTAssertEqual(plan.map { $0.newName }, ["movie.mkv.part"])
        // ...and at completion a FOREIGN name is never stripped (strip keys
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