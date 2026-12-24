import Foundation

// filesScenario, deletefilesScenario — new scenarios of this
// functionality go here, and get registered in SelfTest.swift's registry.

extension SelfTest {
    /// `files` (piece 2g): the file list, the priority round-trip and the
    /// piece-status snapshot report real facts about a genuinely MULTI-FILE
    /// torrent.
    ///
    /// Fixture: `test/fixtures/multifile.torrent` — libtorrent's own
    /// `test/test_torrents/v2_identical_files.torrent`, copied unmodified. It was
    /// verified multi-file BEFORE any assertion was built on it: its info dict
    /// carries `files` as a LIST of 3 entries (`a`, `b`, `c`, 65536 bytes each,
    /// 196608 total), 12 pieces of 16384 bytes, and no `announce` / `url-list`
    /// key at all — so nothing here can touch the network (decisions.md
    /// real-torrent caveat). Its validity is not this scenario's assumption
    /// either: libtorrent's own `test/test_torrent_info.cpp` loads the same file.
    ///
    /// Three checks:
    ///  1. `file-count` — the exact file count, every file's index, name and
    ///     size, and every file's progress being 0.0 (nothing is on disk).
    ///  2. `priorities-roundtrip` — deselect one file, read the priorities back,
    ///     re-select it and read them back again.
    ///  3. `piece-status` — the exact piece count and piece length, a bitmap as
    ///     long as the piece count, and every piece absent.
    ///
    /// NON-VACUITY, by construction:
    ///  - Every asserted value is the fixture's real content (decoded from its
    ///    bencode), not "count >= 2" on an unverified fixture.
    ///  - The round-trip reads the BASELINE before writing anything, so the
    ///    "don't download" subset is provably different from the default; it then
    ///    requires the files it NEVER wrote to still read back as they did, so a
    ///    write that clobbered the whole torrent fails too. libtorrent's priority
    ///    write is asynchronous, so both reads are bounded polls: a write that
    ///    never lands fails instead of passing.
    ///  - `piecesPresent == 0` against an exact pieceCount fails for any
    ///    implementation that reported every piece present or an empty bitmap.
    ///
    /// DELIBERATE omission: this does NOT assert that deselecting a file shrinks
    /// `TorrentStatus.wantedSize`. libtorrent's `total_wanted` is
    /// `min(size_on_disk, calc_bytes(files, picker.want()))` and falls back to
    /// the FULL size when the torrent has no piece picker yet
    /// (torrent.cpp:4693 `if (!has_picker()) return;`), which a freshly added,
    /// not-yet-started torrent may not have — asserting it would encode a timing
    /// guess rather than a fact, the same trap 2f's `isActive` assertion hit.
    /// The value is printed in the details as evidence, not asserted.
    ///
    /// Threading: no @MainActor delivery is asserted here, so this scenario uses
    /// the same DispatchSemaphore bridge as session/addremove/status.
    static func filesScenario(_ scenario: String) -> Bool {
        // The fixture's real contents — decoded from its bencode, not assumed.
        //
        // The expected file paths carry the torrent-name prefix ("identical/a",
        // not "a"): this is a v2 torrent, and libtorrent roots a v2 file tree at
        // the torrent's own name — torrent_info.cpp:1258-1264 passes `name` as
        // extract_files2's root_dir, so every v2 path gains the prefix, while a
        // v1 torrent's paths do not. The bridge reports libtorrent's file list
        // verbatim (file_storage::file_path, the torrent-relative path) rather
        // than stripping a prefix it would have to guess at.
        let expectedName = "identical"
        let expectedFileNames = ["identical/a", "identical/b", "identical/c"]
        let expectedFileSize: Int64 = 65_536
        let expectedPieceCount = 12
        let expectedPieceLength = 16_384
        // The file deselected for the round-trip, and the index it sits at.
        let deselectedIndex = 1

        guard let fixtureDir = ProcessInfo.processInfo.environment["LT_FIXTURE_DIR"] else {
            report(scenario, "fixture-dir", passed: false,
                   detail: "LT_FIXTURE_DIR not set — run via scripts/run-selftest.sh")
            return false
        }
        let fixtureURL = URL(fileURLWithPath: fixtureDir)
            .appendingPathComponent("multifile.torrent")

        let engine = LibTorrentEngine()
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("lt-selftest-files-\(UUID().uuidString)", isDirectory: true)

        let outcome = SyncFlag()
        let semaphore = DispatchSemaphore(value: 0)
        Task {
            defer { semaphore.signal() }
            var ok = true
            do {
                try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
                let settings = SessionSettings(savePath: tempDir, resumeDirectory: tempDir)
                try await engine.start(settings: settings)
                let torrentData = try Data(contentsOf: fixtureURL)
                let id = try await engine.addTorrent(
                    data: torrentData, options: TorrentAddOptions(savePath: tempDir))
                guard let torrent = await engine.torrent(id: id) else {
                    report(scenario, "execution", passed: false, detail: "torrent not visible")
                    ok = false
                    await engine.stop()
                    outcome.value = ok
                    return
                }

                // ---- (1) file-count ------------------------------------------------
                // Bounded poll: the file list needs metadata. The add carries the
                // .torrent, so it is available immediately, but polling costs
                // nothing and cannot mask a slow add.
                var files: [TorrentFile] = []
                var waited = 0.0
                while waited < 4 {
                    if let listed = try? await torrent.files(), !listed.isEmpty {
                        files = listed
                        break
                    }
                    try? await Task.sleep(nanoseconds: 100_000_000)
                    waited += 0.1
                }

                let before = try await torrent.status()
                let countOK = files.count == expectedFileNames.count
                let nameOK = before.name == expectedName
                let indicesOK = files.map(\.index) == Array(0..<files.count)
                let namesOK = files.map(\.name) == expectedFileNames
                let sizesOK = files.allSatisfy { $0.size == expectedFileSize }
                // Nothing is on disk in a fresh temp save path, so every file's
                // progress must be exactly 0.0. This also proves the size path is
                // live: mapFile falls back to 1.0 only for a zero-byte file.
                let progressOK = files.allSatisfy { $0.progress == 0.0 }
                let fileOK = countOK && nameOK && indicesOK && namesOK && sizesOK && progressOK
                // Built OUTSIDE the interpolation below: Swift's string
                // interpolation parser cannot nest one interpolation inside
                // another (the inner `)` closes the outer `\(`).
                let fileDescriptions = files
                    .map { "\($0.index):\($0.name):\($0.size)B:\($0.progress)" }
                    .joined(separator: " ")
                report(scenario, "file-count", passed: fileOK,
                       detail: "id=\(id) name=\(before.name) expected=\(expectedName) "
                             + "count=\(files.count) expected=\(expectedFileNames.count) "
                             + "files=[\(fileDescriptions)] "
                             + "total=\(before.totalSize) wanted=\(before.wantedSize) "
                             + "waitedS=\(String(format: "%.1f", waited))")
                ok = ok && fileOK

                // ---- (2) priorities-roundtrip --------------------------------------
                // Read the BASELINE before writing: libtorrent reports its
                // default_priority for every file of a torrent with no explicit
                // priorities, so nothing may be .notDownloaded yet. Without this
                // read the round-trip could not tell "wrote dont_download" from
                // "read back a value that was already there".
                let baseline = try await torrent.filePriorities()
                guard baseline.count == files.count else {
                    report(scenario, "priorities-roundtrip", passed: false,
                           detail: "baseline unavailable: \(baseline.count) priorities for "
                                 + "\(files.count) files: \(baseline)")
                    ok = false
                    await engine.stop()
                    outcome.value = ok
                    return
                }
                let baselineOK = baseline.allSatisfy { $0 == .normal }

                // Deselect one file.
                try await torrent.setFileSelection(indices: [deselectedIndex], enabled: false)

                // torrent_handle::prioritize_files() is an ASYNCHRONOUS call — the
                // torrent records the new priorities when the underlying disk job
                // completes (documented in LTSession.h; the frozen engine surface
                // exposes no file-priority alert to wait on). Poll for the write
                // instead of assuming it landed, so a write that never takes
                // effect fails here rather than passing vacuously.
                var expectedAfterDeselect = baseline
                expectedAfterDeselect[deselectedIndex] = .notDownloaded
                var afterDeselect = baseline
                var waited2 = 0.0
                while waited2 < 4 {
                    if let now = try? await torrent.filePriorities(),
                       now == expectedAfterDeselect {
                        afterDeselect = now
                        break
                    }
                    try? await Task.sleep(nanoseconds: 100_000_000)
                    waited2 += 0.1
                }
                let deselectOK = afterDeselect == expectedAfterDeselect

                // Restore, and require the priorities to come back to the baseline
                // — this is what fails an implementation that clobbered files it
                // was never asked about.
                try await torrent.setFileSelection(indices: [deselectedIndex], enabled: true)
                var afterRestore = afterDeselect
                var waited3 = 0.0
                while waited3 < 4 {
                    if let now = try? await torrent.filePriorities(), now == baseline {
                        afterRestore = now
                        break
                    }
                    try? await Task.sleep(nanoseconds: 100_000_000)
                    waited3 += 0.1
                }
                let restoreOK = afterRestore == baseline

                let prioritiesOK = baselineOK && deselectOK && restoreOK
                let wantedAfter = (try? await torrent.status())?.wantedSize ?? -1
                report(scenario, "priorities-roundtrip", passed: prioritiesOK,
                       detail: "baseline=\(baseline) "
                             + "afterDeselect[\(deselectedIndex)]=\(afterDeselect) "
                             + "expected=\(expectedAfterDeselect) "
                             + "afterRestore=\(afterRestore) "
                             + "wantedNow=\(wantedAfter) "
                             + "waitedS=\(String(format: "%.1f", waited2))"
                             + "+\(String(format: "%.1f", waited3))")
                ok = ok && prioritiesOK

                // ---- (3) piece-status ---------------------------------------------
                let pieces = try await torrent.pieceStatus()
                let countPiecesOK = pieces.pieceCount == expectedPieceCount
                let lengthOK = pieces.pieceLength == expectedPieceLength
                let bitmapOK = pieces.havePieces.count == pieces.pieceCount
                // Nothing has been downloaded, so no piece can be present.
                let absentOK = pieces.piecesPresent == 0
                let pieceOK = countPiecesOK && lengthOK && bitmapOK && absentOK
                report(scenario, "piece-status", passed: pieceOK,
                       detail: "pieceCount=\(pieces.pieceCount) expected=\(expectedPieceCount) "
                             + "pieceLength=\(pieces.pieceLength) "
                             + "expected=\(expectedPieceLength) "
                             + "bitmap=\(pieces.havePieces.count) "
                             + "present=\(pieces.piecesPresent)")
                ok = ok && pieceOK

                await engine.stop()
            } catch {
                report(scenario, "execution", passed: false, detail: "error: \(error)")
                ok = false
            }
            outcome.value = ok
        }
        semaphore.wait()
        return outcome.value
    }

    /// `deletefiles` (piece 3d): `removeTorrent(id:deleteFiles:)` semantics
    /// proven end to end — the view-model pass-through AND the on-disk
    /// effect, network-independent, against the real LibTorrentEngine with a
    /// temp save dir.
    ///
    /// 🔴 CORRECTION to the carry-forward facts (found by this scenario's
    /// first run, then confirmed in source): the claim "v1 paths carry no
    /// torrent-name prefix (2g)" is FALSE for `file_storage` layout paths.
    /// torrent_info.cpp's v1 decoder (`extract_files` -> `extract_single_file`,
    /// top_level=false) starts `path = root_dir` — the torrent's `name` — and
    /// appends each path element, so a v1 multi-file torrent's layout paths
    /// ARE prefixed with the torrent name, exactly like v2. The runtime
    /// `files()` output confirms it: test1's layout is
    /// `test1/a,test1/b,test1/c,test1/d`. (Also corrected: the fixture's
    /// file names are `a`,`b`,`c`,`d` — the decomposition's
    /// `bee`/`cee`/`dee` is a bencode misreading; sizes 51200/18/19/53248
    /// are right.) The scenario is built on the REAL layout, and the first
    /// run's failure is itself evidence for the semantics: the delete acted
    /// strictly on layout paths and left the (mis-placed) root files alone.
    ///
    /// libtorrent semantics verified from source BEFORE writing any assertion
    /// (the piece's precondition — quoted, not inherited):
    ///  - session_handle.hpp:780-782 documents the flag: "delete the files
    ///    belonging to the torrent from disk. including the part-file, if
    ///    there is one" (`session_handle::delete_files = 0_bit`);
    ///  - session_impl.cpp:5864-5880 `remove_torrent_impl` calls
    ///    `t.delete_files(options)` when the flag is set;
    ///  - torrent.cpp:10267+ `torrent::delete_files` hands the storage to
    ///    the disk thread (`async_delete_files`) — deletion is
    ///    ASYNCHRONOUS: the engine's removeTorrent returning does NOT mean
    ///    the files are gone yet, so the assertions below bounded-poll for
    ///    the on-disk effect instead of checking once;
    ///  - storage_utils.cpp:290-348 `aux::delete_files` is the actual
    ///    semantic: for EVERY file in the torrent's file_storage layout it
    ///    removes `combine_path(save_path, fs.file_path(i))`, then the
    ///    torrent's subdirectories, then the part-file — UNCONDITIONALLY,
    ///    with no "was it downloaded?" check (`delete_one_file` clears
    ///    ENOENT). So for a torrent whose data was never downloaded, the
    ///    flag still deletes exactly "the files matching the torrent's
    ///    layout that exist under the save path" — which is what this
    ///    scenario proves on disk with pre-created fixture files. (The
    ///    session_handle.hpp:814-816 prose says "all the files downloaded
    ///    by this torrent"; the implementation is broader and unconditional,
    ///    and the scenario is built on the implementation.)
    ///
    /// Checks:
    ///  1. `setup-files-present` — all seven fixture-layout files exist at
    ///     their spec paths with the exact fixture sizes BEFORE either
    ///     remove (the spec-mandated anti-vacuity check: "gone" and "kept"
    ///     are both meaningless if nothing was ever there). The save-dir
    ///     listing AND both torrents' `files()` layout names are printed —
    ///     the v2 prefix question (2g) is settled by libtorrent's own view
    ///     of the layout, not by assumption.
    ///  2. `stopped-paused` — both torrents stopped THROUGH THE VIEW MODEL
    ///     (`stop(id)` = setAutoManage(false)+pause, the 2i/3c pattern)
    ///     reach `.paused` within the bound — the stop is verified, not
    ///     assumed, before the removes.
    ///  3. `delete-true-removes` — remove test1 through the view model with
    ///     deleteFiles: true: row gone, session entry gone, and its four
    ///     pre-created files GONE within the bounded poll (per-file
    ///     existence evidence printed). multifile's files must be untouched
    ///     by the OTHER torrent's deletion (shared save dir).
    ///  4. `delete-false-keeps` — remove multifile through the view model
    ///     with deleteFiles: false: row gone, session empty, and its three
    ///     pre-created files (at the `identical/`-prefixed paths) STILL present with
    ///     exact sizes after a 1 s stability window (a late async delete
    ///     would be caught), existence evidence printed.
    ///
    /// Threading: the `waitForMainActorFlag` pattern (2f) — the @MainActor
    /// view model and engine event delivery need the pumped run loop.
    /// Timing budget (re-checked per 3b/3c's margin warnings): stop-poll 4 s
    /// + delete-poll 4 s + 1 s stability = 9 s worst case, plus engine
    /// start/adds — under the 15 s scenario timeout and the 20 s watchdog.
    static func deletefilesScenario(_ scenario: String) -> Bool {
        guard let fixtureDir = ProcessInfo.processInfo.environment["LT_FIXTURE_DIR"] else {
            report(scenario, "fixture-dir", passed: false,
                   detail: "LT_FIXTURE_DIR not set — run via scripts/run-selftest.sh")
            return false
        }
        let fileFixtureURL = URL(fileURLWithPath: fixtureDir)
            .appendingPathComponent("test1.torrent")
        let multiFixtureURL = URL(fileURLWithPath: fixtureDir)
            .appendingPathComponent("multifile.torrent")

        let engine = LibTorrentEngine()
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("lt-selftest-deletefiles-\(UUID().uuidString)", isDirectory: true)

        // The seven fixture-layout files with their fixture sizes — at the
        // REAL layout paths (see the correction note above): BOTH fixtures'
        // layout paths carry the torrent-name prefix (v1 included). The
        // printed files() layout and save-dir listing below settle the shape
        // with libtorrent's own view, not assumption.
        let test1Files: [(String, Int)] = [
            ("test1/a", 51200), ("test1/b", 18), ("test1/c", 19), ("test1/d", 53248),
        ]
        let multiFiles: [(String, Int)] = [
            ("identical/a", 65536), ("identical/b", 65536), ("identical/c", 65536),
        ]

        let scenarioFinished = SyncFlag()
        let outcome = SyncFlag()

        Task {
            defer { scenarioFinished.value = true }
            var ok = true
            do {
                try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
                // Pre-create the fixture-layout files BEFORE the adds and
                // removes (contents are irrelevant — the torrents are paused
                // and never check; the SIZES are the evidence).
                for (rel, size) in test1Files + multiFiles {
                    let url = tempDir.appendingPathComponent(rel)
                    try FileManager.default.createDirectory(
                        at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try Data(repeating: 0x41, count: size).write(to: url)
                }

                let settings = SessionSettings(savePath: tempDir, resumeDirectory: tempDir)
                try await engine.start(settings: settings)

                // The driving Task is NOT main-actor isolated (it runs on the
                // cooperative pool while the main thread pumps the run loop),
                // so every view-model access — including the isolated init —
                // is awaited across the main-actor boundary.
                let vm = await TorrentListViewModel(engine: engine, savePath: tempDir)
                await vm.attach()

                // Both adds THROUGH THE VIEW MODEL — the pass-through under
                // test is the remove's, but the adds exercise the same
                // injected-savePath plumbing the fixtures depend on.
                let id1 = try await vm.add(torrentData: Data(contentsOf: fileFixtureURL))
                let id2 = try await vm.add(torrentData: Data(contentsOf: multiFixtureURL))

                // ---- (1) setup-files-present -------------------------------------
                // Anti-vacuity: every file asserted below must EXIST (with the
                // exact fixture size) before either remove.
                var problems: [String] = []
                var presentLabels: [String] = []
                for (rel, size) in test1Files + multiFiles {
                    let url = tempDir.appendingPathComponent(rel)
                    let label = existenceLabel(url)
                    presentLabels.append("\(rel)=\(label)")
                    let actual = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize
                    if actual != size {
                        problems.append("\(rel)=[\(label)] want \(size)B")
                    }
                }
                let setupOK = problems.isEmpty
                // libtorrent's own view of each layout — the exact relative
                // paths aux::delete_files will act on (files() maps
                // fs.file_path(index), LTSession.mm). Printed, and the v2
                // prefix is thereby settled by evidence, not assumption.
                let torrent1 = await engine.torrent(id: id1)
                let layout1 = (try? await torrent1?.files())?.map { $0.name } ?? ["<query failed>"]
                let torrent2 = await engine.torrent(id: id2)
                let layout2 = (try? await torrent2?.files())?.map { $0.name } ?? ["<query failed>"]
                let setupListing = saveDirListing(tempDir)
                let layout1Text = layout1.joined(separator: ",")
                let layout2Text = layout2.joined(separator: ",")
                let presentText = presentLabels.joined(separator: " ")
                let problemText = problems.joined(separator: "; ")
                report(scenario, "setup-files-present", passed: setupOK,
                       detail: "saveDir=\(tempDir.path) files=[\(presentText)] "
                             + "test1Layout=[\(layout1Text)] "
                             + "multifileLayout=[\(layout2Text)] "
                             + "saveDirListing=[\(setupListing)]"
                             + (setupOK ? "" : " problems=[\(problemText)]"))
                ok = ok && setupOK

                // ---- (2) stopped-paused -------------------------------------------
                // Both stopped THROUGH THE VIEW MODEL, then verified via
                // bounded polls — the stop is observed, not assumed (a fresh
                // torrent reads .queued; .paused requires the
                // setAutoManage(false)+pause pattern, 2i/3c).
                try await vm.stop(id: id1)
                try await vm.stop(id: id2)
                var stopped1 = false
                var stopped2 = false
                var state1Text = "nil"
                var state2Text = "nil"
                var waited = 0.0
                while waited < 4 {
                    await vm.refreshStatuses()
                    let rowsNow = await vm.rows
                    let s1 = rowsNow.first(where: { $0.id == id1 })?.state
                    let s2 = rowsNow.first(where: { $0.id == id2 })?.state
                    state1Text = s1.map(stateName) ?? "nil"
                    state2Text = s2.map(stateName) ?? "nil"
                    stopped1 = s1 == .paused
                    stopped2 = s2 == .paused
                    if stopped1 && stopped2 { break }
                    try? await Task.sleep(nanoseconds: 100_000_000)
                    waited += 0.1
                }
                let stopOK = stopped1 && stopped2
                report(scenario, "stopped-paused", passed: stopOK,
                       detail: "id1=\(id1) state=\(state1Text) id2=\(id2) state=\(state2Text) "
                             + "want paused/paused waitedS=\(seconds(waited))")
                ok = ok && stopOK

                // ---- (3) delete-true-removes --------------------------------------
                // The row must exist BEFORE the remove, or "row gone" proves
                // nothing. File deletion is asynchronous on libtorrent's disk
                // threads (torrent.cpp delete_files -> async_delete_files), so
                // the effect is bounded-pollled, not checked once.
                let rowsBeforeDel = await vm.rows
                let row1Before = rowsBeforeDel.contains { $0.id == id1 }
                try await vm.remove(id: id1, deleteFiles: true)
                let rowsAfterDel = await vm.rows
                let row1Gone = !rowsAfterDel.contains { $0.id == id1 }
                let session1Gone = await engine.torrent(id: id1) == nil
                var filesGone = false
                var perFileText = ""
                var waited2 = 0.0
                while waited2 < 4 {
                    let labels = test1Files.map { (rel, _) -> String in
                        let url = tempDir.appendingPathComponent(rel)
                        return "\(rel)=\(existenceLabel(url))"
                    }
                    perFileText = labels.joined(separator: " ")
                    filesGone = test1Files.allSatisfy {
                        !FileManager.default.fileExists(
                            atPath: tempDir.appendingPathComponent($0.0).path)
                    }
                    if filesGone { break }
                    try? await Task.sleep(nanoseconds: 100_000_000)
                    waited2 += 0.1
                }
                // The OTHER torrent's files share the save dir and must be
                // untouched by this torrent's deletion.
                let siblingIntact = multiFiles.allSatisfy {
                    FileManager.default.fileExists(
                        atPath: tempDir.appendingPathComponent($0.0).path)
                }
                let delTrueOK = row1Before && row1Gone && session1Gone
                    && filesGone && siblingIntact
                let delListing = saveDirListing(tempDir)
                report(scenario, "delete-true-removes", passed: delTrueOK,
                       detail: "id=\(id1) rowBefore=\(row1Before) expected=true "
                             + "rowGone=\(row1Gone) expected=true "
                             + "sessionGone=\(session1Gone) expected=true "
                             + "filesGone=\(filesGone) expected=true "
                             + "siblingFilesIntact=\(siblingIntact) expected=true "
                             + "test1Files=[\(perFileText)] "
                             + "saveDirAfter=[\(delListing)] waitedS=\(seconds(waited2))")
                ok = ok && delTrueOK

                // ---- (4) delete-false-keeps ---------------------------------------
                // Same pass-through, other direction: the flag off must leave
                // the data in place. A 1 s stability window before the final
                // existence check catches any (wrongly triggered) late async
                // delete; exact sizes are re-asserted, so the check is
                // path-strict AND content-strict.
                let rowsBeforeKeep = await vm.rows
                let row2Before = rowsBeforeKeep.contains { $0.id == id2 }
                try await vm.remove(id: id2, deleteFiles: false)
                let rowsAfterKeep = await vm.rows
                let row2Gone = !rowsAfterKeep.contains { $0.id == id2 }
                let sessionEmpty = await engine.torrents().count == 0
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                var keepLabels: [String] = []
                var allKept = true
                for (rel, size) in multiFiles {
                    let url = tempDir.appendingPathComponent(rel)
                    let label = existenceLabel(url)
                    keepLabels.append("\(rel)=\(label)")
                    let actual = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize
                    if actual != size { allKept = false }
                }
                let keepOK = row2Before && row2Gone && sessionEmpty && allKept
                let keepText = keepLabels.joined(separator: " ")
                let keepListing = saveDirListing(tempDir)
                report(scenario, "delete-false-keeps", passed: keepOK,
                       detail: "id=\(id2) rowBefore=\(row2Before) expected=true "
                             + "rowGone=\(row2Gone) expected=true "
                             + "sessionEmpty=\(sessionEmpty) expected=true "
                             + "filesKept=\(allKept) expected=true "
                             + "multiFiles=[\(keepText)] "
                             + "saveDirAfter=[\(keepListing)]")
                ok = ok && keepOK

                await engine.stop()
                // Clean up: nothing test-generated may outlive the scenario.
                try? FileManager.default.removeItem(at: tempDir)
            } catch {
                report(scenario, "execution", passed: false, detail: "error: \(error)")
                ok = false
            }
            outcome.value = ok
        }

        // Main thread: pump the run loop so @MainActor work (the view model
        // and the engine's event delivery) can run, until the driving Task
        // finishes.
        if !waitForMainActorFlag(scenarioFinished, timeout: 15) {
            report(scenario, "execution", passed: false,
                   detail: "scenario did not finish within 15s")
        }
        return outcome.value
    }
}
