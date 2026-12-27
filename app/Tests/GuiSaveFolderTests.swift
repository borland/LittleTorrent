import XCTest
@testable import LittleTorrent

// The GUI add rule (GuiSaveFolder.swift) with the panel as an injected
// step, so tests never present a real NSOpenPanel — that's what the seam
// is for. Pinned: folder mode returns the configured URL without touching
// the panel; ask-each-time returns the panel's choice; cancellation (nil)
// propagates so the caller skips the add silently.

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