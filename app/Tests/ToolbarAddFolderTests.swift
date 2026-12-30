import XCTest
@testable import LittleTorrent

// The toolbar "+"-add save-folder rule (GuiSaveFolderRule's
// `resolveForToolbarAdd` / `toolbarAddSeedFolder`, GuiSaveFolder.swift)
// with the panel as an injected step, so tests never present a real
// NSOpenPanel — that's the seam's whole purpose. Pinned: the rule ALWAYS
// asks (folder mode included — the requirement: the user can pick a
// non-standard destination in the add flow); the seed is the configured
// fixed folder under `.folder` and nil under `.askEachTime` (the chooser
// opens on its own Downloads default); cancellation propagates nil so the
// caller adds nothing. Plus the boundary: the passive paths (drop,
// LaunchServices router) keep the shared unseeded rule, and the view's
// wiring is source-pinned (the view never runs in tests).

final class ToolbarAddFolderTests: XCTestCase {

    // MARK: Pure decision logic

    func testFolderModeSeedsThePanelWithTheConfiguredFolder() {
        let folder = URL(fileURLWithPath: "/tmp/lt-xctest-toolbaraddfolder")
        XCTAssertEqual(
            GuiSaveFolderRule.toolbarAddSeedFolder(saveLocation: .folder(folder)),
            folder,
            "a fixed folder seeds the chooser — Enter accepts it in one "
            + "keystroke, which is what makes always-asking affordable")
    }

    func testAskEachTimeSeedsNilSoTheChooserOpensOnItsOwnDefault() {
        XCTAssertNil(
            GuiSaveFolderRule.toolbarAddSeedFolder(saveLocation: .askEachTime),
            "ask-each-time seeds nil — the chooser's Downloads default is "
            + "exactly the shared rule's panel behavior, unchanged")
    }

    func testToolbarAddAlwaysPresentsThePanelAndReturnsItsChoice() async {
        let folder = URL(fileURLWithPath: "/tmp/lt-xctest-toolbaraddfolder")
        let chosen = URL(fileURLWithPath: "/tmp/lt-xctest-toolbaraddfolder-chosen")
        var presentedSeed: URL??
        let result = await GuiSaveFolderRule.resolveForToolbarAdd(
            saveLocation: .folder(folder)
        ) { seed in
            presentedSeed = seed
            return chosen
        }
        XCTAssertEqual(presentedSeed ?? nil, folder,
                       "the panel must open inside the configured folder")
        XCTAssertEqual(result, chosen,
                       "the panel's choice is the explicit per-add override")
    }

    func testToolbarAddUnderFolderModeStillPresentsThePanel() async {
        // The requirement's core pin: a fixed-folder preference must NOT
        // silence the choice — the "+" paths always ask. A regression to
        // the shared rule's mode switch (folder mode returning the URL
        // without a panel) fails here.
        var panelPresented = false
        let result = await GuiSaveFolderRule.resolveForToolbarAdd(
            saveLocation: .folder(
                URL(fileURLWithPath: "/should/never/be/returned"))
        ) { _ in
            panelPresented = true
            return URL(fileURLWithPath: "/tmp/lt-xctest-toolbaraddfolder-chosen")
        }
        XCTAssertTrue(panelPresented,
                      "the toolbar rule must present the chooser even in "
                        + "folder mode — that IS the requirement")
        XCTAssertEqual(result,
                       URL(fileURLWithPath: "/tmp/lt-xctest-toolbaraddfolder-chosen"),
                       "folder mode's configured URL must NOT leak through "
                        + "as the result — the panel's answer is the override")
    }

    func testToolbarAddCancellationPropagatesNilSoNothingIsAdded() async {
        let result = await GuiSaveFolderRule.resolveForToolbarAdd(
            saveLocation: .askEachTime
        ) { _ in
            nil // the user cancelled
        }
        XCTAssertNil(result,
                     "cancellation returns nil — the caller skips the add "
                     + "silently; for the file batch this means NOTHING "
                     + "is added (the requirement's cancel semantics)")
    }

    // MARK: View wiring (source-pinned — the view never runs in tests)

    /// TorrentListView.swift located relative to THIS test file's source
    /// path — the tests run from the repo checkout, so the source tree
    /// is the addressable truth (StartStopToggleTests' idiom). A missing
    /// file THROWS: the pins below must never pass vacuously.
    private func listViewSource(
        file: StaticString = #filePath, line: UInt = #line
    ) throws -> String {
        let url = URL(fileURLWithPath: "\(file)")
            .deletingLastPathComponent()
            .appendingPathComponent("../Sources/UI/TorrentListView.swift")
        let source = try String(
            contentsOf: url, encoding: .utf8)
        XCTAssertFalse(source.isEmpty, "view source read empty",
                       file: file, line: line)
        return source
    }

    /// One member's text: from its declaration to the next member's doc
    /// comment (or end of source) — scoped so another function's call
    /// sites cannot satisfy (or break) a pin meant for this one.
    private func memberText(
        _ source: String,
        named declaration: String,
        file: StaticString = #filePath, line: UInt = #line
    ) throws -> String {
        let start = try XCTUnwrap(
            source.range(of: declaration).map { $0.lowerBound },
            "\(declaration) is missing from the view",
            file: file, line: line)
        let rest = source[start...]
        let end = rest.range(of: "\n    /// ")?.lowerBound
            ?? rest.endIndex
        return String(rest[..<end])
    }

    func testToolbarFileAddResolvesOneFolderBeforeTheBatchLoop() throws {
        // The chooser resolves ONCE for the whole batch, BEFORE the
        // per-file loop — a cancel therefore adds nothing, and N files
        // never present N choosers.
        let source = try listViewSource()
        let body = try memberText(source, named: "private func addTorrentFiles")
        XCTAssertTrue(
            body.contains(
                "guard let savePath = await toolbarAddSaveFolder() else { return }"),
            "the file-add path must resolve the folder through the "
            + "always-asks toolbar rule and skip on cancel")
        let chooserIndex = try XCTUnwrap(
            body.range(of: "toolbarAddSaveFolder()").map { $0.lowerBound },
            "the toolbar chooser call is missing from addTorrentFiles")
        let loopIndex = try XCTUnwrap(
            body.range(of: "for url in urls").map { $0.lowerBound },
            "the batch loop is missing from addTorrentFiles")
        XCTAssertLessThan(
            body.distance(from: body.startIndex, to: chooserIndex),
            body.distance(from: body.startIndex, to: loopIndex),
            "the folder must resolve BEFORE the loop — cancelling the "
            + "chooser adds no file at all")
        XCTAssertFalse(body.contains("guiSaveFolder()"),
                       "the file-add path must NOT use the passive shared "
                       + "rule — the requirement scopes the choice to the "
                       + "+ button")
    }

    func testToolbarMagnetAddResolvesThroughTheAlwaysAsksRule() throws {
        let source = try listViewSource()
        let body = try memberText(source, named: "private func addMagnetGUI")
        XCTAssertTrue(
            body.contains(
                "guard let savePath = await toolbarAddSaveFolder() else { return }"),
            "the magnet-add path must resolve the folder through the "
            + "always-asks toolbar rule and skip on cancel")
        XCTAssertFalse(body.contains("guiSaveFolder()"),
                       "the magnet-add path must NOT use the passive "
                       + "shared rule")
    }

    func testDropPathKeepsThePassiveSharedRule() throws {
        // The boundary: drops are a passive path — they keep the shared
        // rule (fixed folder under `.folder`, panel under ask-each-time),
        // exactly as before this feature.
        let source = try listViewSource()
        let body = try memberText(source, named: "private func handleDroppedTorrents")
        XCTAssertTrue(body.contains("await guiSaveFolder()"),
                      "the drop path must keep the passive shared rule")
        XCTAssertFalse(body.contains("toolbarAddSaveFolder"),
                       "the drop path must NOT adopt the toolbar rule")
    }

    func testSharedRuleHelperStillReadsTheUnseededResolve() throws {
        // The passive helper's body must be the UNSEEDED `resolve()` —
        // the router and the drop path ride it, so seeding it here would
        // silently change their behavior.
        let source = try listViewSource()
        let body = try memberText(source, named: "private func guiSaveFolder")
        XCTAssertTrue(body.contains("GuiSaveFolderRule.resolve()"),
                      "the passive helper must read the unseeded shared rule")
        XCTAssertFalse(body.contains("resolveForToolbarAdd"),
                       "the passive helper must NOT read the toolbar rule")
    }

    func testScriptingAddPathNeverPresentsAPanel() throws {
        // The boundary, pinned at the scripting path's own source: the AE
        // add calls go straight to the view model with NO save-path
        // argument (the provider's no-panel default — a synchronous AE
        // handler must never present a modal panel), and never learn
        // about either save-folder rule.
        let url = URL(fileURLWithPath: "\( #filePath )")
            .deletingLastPathComponent()
            .appendingPathComponent("../Sources/Scripting/ScriptingCommands.swift")
        let source = try String(contentsOf: url, encoding: .utf8)
        XCTAssertFalse(source.isEmpty, "scripting source read empty")
        XCTAssertTrue(source.contains("viewModel.addMagnet(link: link)"),
                      "the AE magnet add must call the view model with no "
                      + "save-path argument (the no-panel default)")
        XCTAssertFalse(source.contains("resolveForToolbarAdd"),
                       "the AE path must NOT adopt the toolbar rule")
        XCTAssertFalse(source.contains("GuiSaveFolderRule"),
                       "the AE path must NOT present any save-folder "
                       + "chooser — panels and AE do not mix")
    }

    func testOpenRouterBoundaryIsUnchanged() throws {
        // The boundary, pinned at the router's own source: LaunchServices
        // opens keep the passive shared rule and never learn about the
        // toolbar rule.
        let url = URL(fileURLWithPath: "\( #filePath )")
            .deletingLastPathComponent()
            .appendingPathComponent("../Sources/UI/TorrentOpenRouter.swift")
        let source = try String(contentsOf: url, encoding: .utf8)
        XCTAssertFalse(source.isEmpty, "router source read empty")
        XCTAssertTrue(source.contains("GuiSaveFolderRule.resolve()"),
                      "the router must keep the passive shared rule")
        XCTAssertFalse(source.contains("resolveForToolbarAdd"),
                       "the router must NOT adopt the toolbar rule — "
                       + "non-+ add paths keep the default behavior")
    }
}