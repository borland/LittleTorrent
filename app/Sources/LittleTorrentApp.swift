import SwiftUI
import Foundation

// Minimal app skeleton. No content, no logic — pieces after 1h fill this in.
//
// Launch dispatch (piece 2c): if LT_SELFTEST=<scenario> is set in the
// environment, init runs the named selftest scenario and exits 0/1 (headless
// verification, driven by scripts/run-selftest.sh). Unset -> normal GUI path.
// The piece 1i smoke-test version print is retired here: the `session`
// selftest scenario covers it headlessly, with a positive PASS line.
@main
struct LittleTorrentApp: App {
    init() {
        if let scenario = ProcessInfo.processInfo.environment["LT_SELFTEST"] {
            SelfTest.run(scenario: scenario)
        }
    }

    var body: some Scene {
        WindowGroup {
            EmptyView()
        }
    }
}