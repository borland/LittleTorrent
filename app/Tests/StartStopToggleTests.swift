import AppKit
import XCTest
@testable import LittleTorrent

// The toolbar Start/Stop toggle: the pure action derivation
// (isActive-first), byte-pinned title/symbol constants, runtime SF
// Symbol availability, and source-pinned view wiring — the toggle
// binds the ONE derivation over the visible selection.

final class StartStopToggleTests: XCTestCase {

    private func makeRow(
        id: TorrentID = "abc",
        state: TorrentState?
    ) -> TorrentRow {
        TorrentRow(id: id, name: id, progress: 0.0, state: state)
    }

    // MARK: Action derivation

    func testActionIsNilForEmptySelection() {
        XCTAssertNil(StartStopToggle.action(for: []))
    }

    func testActionIsNilWhenAllStatesUnobserved() {
        // nil-state honesty: an unknown state claims no action — the
        // same rule the row predicates derive from.
        XCTAssertNil(StartStopToggle.action(
            for: [makeRow(id: "a", state: nil),
                  makeRow(id: "b", state: nil)]))
    }

    func testActionIsStopWhenAnyRowIsActive() {
        // The isActive-first rule: one running torrent flips the
        // button to stop, whatever else the selection holds.
        for active: TorrentState in [.downloading, .seeding, .checking,
                                     .checkingResumeData,
                                     .fetchingMetadata, .allocating,
                                     .moving] {
            XCTAssertEqual(
                StartStopToggle.action(
                    for: [makeRow(id: "a", state: .paused),
                          makeRow(id: "b", state: active)]),
                .stop,
                "an active torrent (\(active)) must read as stop")
        }
    }

    func testActionIsStopForAllActiveSelection() {
        XCTAssertEqual(
            StartStopToggle.action(
                for: [makeRow(id: "a", state: .downloading),
                      makeRow(id: "b", state: .seeding)]),
            .stop)
    }

    func testActionIsStartWhenAllPaused() {
        // A paused selection reads "not started": play (resume), NOT
        // stop — the paused rows are stopEnabled, but the toggle's
        // rule is isActive-first.
        XCTAssertEqual(
            StartStopToggle.action(
                for: [makeRow(id: "a", state: .paused)]),
            .start)
        XCTAssertEqual(
            StartStopToggle.action(
                for: [makeRow(id: "a", state: .paused),
                      makeRow(id: "b", state: .paused)]),
            .start)
    }

    func testActionIsStartWhenAllStopped() {
        // Stopped rows re-add via Start.
        XCTAssertEqual(
            StartStopToggle.action(
                for: [makeRow(id: "a", state: .stopped),
                      makeRow(id: "b", state: .stopped)]),
            .start)
    }

    func testActionIsStartForPausedAndStoppedMixWithoutActive() {
        XCTAssertEqual(
            StartStopToggle.action(
                for: [makeRow(id: "a", state: .paused),
                      makeRow(id: "b", state: .stopped),
                      makeRow(id: "c", state: nil)]),
            .start)
    }

    func testActionIsStopForActiveAndStoppedMix() {
        // Stopped rows absorb the bulk stop idempotently (the view
        // model's documented no-op); the running one decides the icon.
        XCTAssertEqual(
            StartStopToggle.action(
                for: [makeRow(id: "a", state: .downloading),
                      makeRow(id: "b", state: .stopped)]),
            .stop)
    }

    func testEnabledActionAlwaysAdmitsAtLeastOneRow() {
        // Enablement guarantee: a non-nil action always has a row that
        // admits it — stop needs a stoppable row, start a startEnabled
        // one.
        let selections: [[TorrentRow]] = [
            [makeRow(id: "a", state: .downloading)],
            [makeRow(id: "a", state: .paused)],
            [makeRow(id: "a", state: .stopped)],
            [makeRow(id: "a", state: .seeding),
             makeRow(id: "b", state: .stopped)],
            [makeRow(id: "a", state: .paused),
             makeRow(id: "b", state: .downloading)],
            [makeRow(id: "a", state: nil)],
            [],
        ]
        for rows in selections {
            guard let action = StartStopToggle.action(for: rows) else {
                continue
            }
            switch action {
            case .start:
                XCTAssertTrue(rows.contains(where: \.startEnabled))
            case .stop:
                XCTAssertTrue(rows.contains(where: \.stopEnabled))
            }
        }
        // Non-vacuity: the spread above must exercise BOTH actions.
        let actions = Set(selections.compactMap {
            StartStopToggle.action(for: $0)
        })
        XCTAssertEqual(actions, [.start, .stop])
    }

    // MARK: Titles + symbols (byte-pinned)

    func testTitlesPinned() {
        // The same words the context menu's buttons use.
        XCTAssertEqual(StartStopToggle.title(for: .start), "Start")
        XCTAssertEqual(StartStopToggle.title(for: .stop), "Stop")
        // The disabled reading: the neutral "Start" affordance.
        XCTAssertEqual(StartStopToggle.title(for: nil), "Start")
    }

    func testSymbolNamesPinned() {
        // Pinned verbatim: a silent rename would still "resolve"
        // (a different valid symbol) while the toolbar's meaning
        // drifted.
        XCTAssertEqual(StartStopToggle.symbolName(for: .start), "play")
        XCTAssertEqual(StartStopToggle.symbolName(for: .stop), "stop")
        XCTAssertEqual(StartStopToggle.symbolName(for: nil), "play")
    }

    func testSymbolsResolveAtRuntime() {
        // A missing SF Symbol renders as an empty box — availability
        // is a fact worth pinning.
        for action in [StartStopToggle.Action.start, .stop, nil] {
            XCTAssertNotNil(
                NSImage(systemSymbolName:
                            StartStopToggle.symbolName(for: action),
                        accessibilityDescription: nil),
                "SF Symbol [\(StartStopToggle.symbolName(for: action))] "
                + "does not resolve on this host")
        }
    }

    // MARK: View wiring (source-pinned — the view never runs in tests)

    /// TorrentListView.swift located relative to this test file's source
    /// path. A missing file THROWS — the pins must never pass vacuously.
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

    func testViewBindsTheOneDerivationOverVisibleSelection() throws {
        // The toolbar button's icon, tooltip, and enablement ALL read
        // StartStopToggle.action over the visible selection — the view
        // holds no rule of its own.
        let source = try listViewSource()
        XCTAssertTrue(
            source.contains("StartStopToggle.action(for: toolbarVisibleSelection)"),
            "the toolbar toggle must bind the ONE derivation over the "
            + "visible selection")
        XCTAssertTrue(source.contains("StartStopToggle.symbolName("),
                      "the toolbar icon must read the derivation's symbol")
        XCTAssertTrue(source.contains("StartStopToggle.title("),
                      "the tooltip/accessibility label must read the "
                      + "derivation's title")
        XCTAssertTrue(source.contains(".disabled(action == nil)"),
                      "the button must disable exactly when no action "
                      + "is admitted")
    }

    func testViewRoutesTheToggleThroughTheBulkViewModelActions() throws {
        // The action must dispatch through the view model's bulk
        // start(ids:)/stop(ids:). Pinned at the toggle's own call site
        // and the dispatcher's body: the context menu also contains the
        // same strings, so whole-source pins would pass with the toggle's
        // wiring removed.
        let source = try listViewSource()
        XCTAssertTrue(
            source.contains(
                "performStartStop(action, targets: toolbarVisibleSelection)"),
            "the toggle's button must route through performStartStop over "
            + "the visible selection")
        // The dispatcher's own body must carry the bulk calls (scoped to
        // the function's text, so the context menu's earlier occurrences
        // cannot satisfy the pin).
        let body = try XCTUnwrap(
            source.range(of: "private func performStartStop").map {
                String(source[$0.lowerBound...])
            },
            "performStartStop is missing from the view",
            file: #file, line: #line)
        XCTAssertTrue(body.contains("viewModel.start(ids:"),
                      "the toggle's start must route through the bulk "
                      + "view-model action")
        XCTAssertTrue(body.contains("viewModel.stop(ids:"),
                      "the toggle's stop must route through the bulk "
                      + "view-model action")
    }
}