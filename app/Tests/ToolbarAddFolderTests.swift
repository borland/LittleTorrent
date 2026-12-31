import XCTest
@testable import LittleTorrent

// The toolbar "+"-add save-folder rule, with the panel injected so no real
// NSOpenPanel is ever presented. Pinned: the rule always asks (folder mode
// included), the seed is the configured folder under .folder and nil under
// .askEachTime, and cancellation propagates nil. Passive paths (drop,
// LaunchServices router) keep the shared unseeded rule; the view's wiring
// is source-pinned because the view never runs in tests.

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
        // A fixed-folder preference must not silence the choice — folder
        // mode must not return the URL without a panel.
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

    // MARK: View wiring (source-pinned)

    /// Source located relative to this test file so pins never pass
    /// vacuously — a missing file throws.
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

    /// Scoped to one member (its declaration up to the next doc comment)
    /// so another function's call sites cannot satisfy a pin meant for this one.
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
        // The chooser resolves once, before the per-file loop: a cancel
        // adds nothing and N files never present N choosers.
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
        let source = try listViewSource()
        let body = try memberText(source, named: "private func handleDroppedTorrents")
        XCTAssertTrue(body.contains("await guiSaveFolder()"),
                      "the drop path must keep the passive shared rule")
        XCTAssertFalse(body.contains("toolbarAddSaveFolder"),
                       "the drop path must NOT adopt the toolbar rule")
    }

    func testSharedRuleHelperStillReadsTheUnseededResolve() throws {
        // The router and drop path ride this helper; seeding it would
        // silently change their behavior.
        let source = try listViewSource()
        let body = try memberText(source, named: "private func guiSaveFolder")
        XCTAssertTrue(body.contains("GuiSaveFolderRule.resolve()"),
                      "the passive helper must read the unseeded shared rule")
        XCTAssertFalse(body.contains("resolveForToolbarAdd"),
                       "the passive helper must NOT read the toolbar rule")
    }

    func testScriptingAddPathNeverPresentsAPanel() throws {
        // A synchronous AE handler must never present a modal panel.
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