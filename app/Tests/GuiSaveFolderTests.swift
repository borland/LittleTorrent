import XCTest
@testable import LittleTorrent

// Default-handler requirement XCTest surface: the extracted GUI add rule
// (GuiSaveFolder.swift — GuiSaveFolderRule, moved out of TorrentListView's
// private 5c methods so the list view's add paths and the LaunchServices
// open path share ONE rule). The rule's PURE shape — the mode switch with
// the panel as an injected step — is pinned here; the production resolve()
// (live preference read + real NSOpenPanel) is presentation-adjacent and
// its panel leg is deliberately NOT unit-tested (a test must never present
// a real panel — the seam exists precisely so none can).
//
// Coverage: folder mode returns the configured URL WITHOUT touching the
// panel (mutation pin: a mutation that presents the panel in folder mode
// fails the recording flag); ask-each-time presents and returns the
// panel's choice; cancellation (nil) propagates so the caller skips the
// add silently (5c's contract).

final class GuiSaveFolderTests: XCTestCase {

    func testFolderModeReturnsTheUrlWithoutPresentingThePanel() async {
        var panelPresented = false
        let folder = URL(fileURLWithPath: "/tmp/lt-xctest-guisavefolder")
        let result = await GuiSaveFolderRule.resolve(
            saveLocation: .folder(folder)
        ) {
            panelPresented = true
            return URL(fileURLWithPath: "/should/never/be/used")
        }
        XCTAssertEqual(result, folder,
                       "folder mode must return the configured folder as the "
                       + "explicit per-add override")
        XCTAssertFalse(panelPresented,
                       "folder mode must NOT present a panel — the mutation "
                       + "pin for 5c's mode switch")
    }

    func testAskEachTimePresentsThePanelAndReturnsItsChoice() async {
        let chosen = URL(fileURLWithPath: "/tmp/lt-xctest-guisavefolder-chosen")
        var panelPresented = false
        let result = await GuiSaveFolderRule.resolve(
            saveLocation: .askEachTime
        ) {
            panelPresented = true
            return chosen
        }
        XCTAssertTrue(panelPresented,
                      "ask-each-time must present the folder chooser")
        XCTAssertEqual(result, chosen,
                       "the panel's choice is the explicit override")
    }

    func testAskEachTimeCancellationPropagatesNil() async {
        let result = await GuiSaveFolderRule.resolve(
            saveLocation: .askEachTime
        ) {
            nil // the user cancelled
        }
        XCTAssertNil(result,
                     "cancellation returns nil — the caller skips the add "
                     + "silently (5c's contract, restated in GuiSaveFolder.swift)")
    }
}