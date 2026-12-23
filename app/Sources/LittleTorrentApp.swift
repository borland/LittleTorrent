import SwiftUI

// Minimal app skeleton. No content, no logic — pieces after 1h fill this in.
// The init() smoke test (piece 1i) prints libtorrent's version to stdout so
// the Swift -> Objective-C++ -> libtorrent link can be observed headlessly.
@main
struct LittleTorrentApp: App {
    init() {
        // The ObjC method imports into Swift as String?, so unwrap explicitly
        // rather than letting interpolation print an Optional debug description.
        let version = SmokeBridge.libtorrentVersion() ?? "<nil>"
        fputs("\(version)\n", stdout)
        fflush(stdout)
    }

    var body: some Scene {
        WindowGroup {
            EmptyView()
        }
    }
}