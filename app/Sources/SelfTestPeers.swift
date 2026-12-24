import Foundation

// peersScenario — new scenarios of this
// functionality go here, and get registered in SelfTest.swift's registry.

extension SelfTest {
    /// `peers` (piece 2h): the tracker list and the peer list report real facts.
    ///
    /// ## The tracker assertion — why a magnet `tr=` parameter
    ///
    /// The 2h spec asked for "the fixture's tracker list contains its announce
    /// URL", but `test/fixtures/test1.torrent` has NO `announce` key — verified
    /// independently for this scenario (neither the byte sequence `announce` nor
    /// `url-list` occurs anywhere in its 366 bytes) — and piece 2e chose it that
    /// way precisely so the suite stays network-independent. The alpine magnet
    /// used elsewhere carries only `xt=` and `dn=`, so its tracker list is
    /// legitimately empty too.
    ///
    /// The assertion is therefore made through a THIRD route: a magnet link
    /// carrying two `tr=` parameters on the reserved `.invalid` host. That works
    /// with no network and no new fixture, and it was verified in the vendored
    /// source @ f842b09 rather than assumed:
    ///  - `parse_magnet_uri` pushes every `tr=` value into
    ///    `add_torrent_params::trackers` plus a matching `tracker_tiers` entry
    ///    (src/magnet_uri.cpp:313-330), gated only by
    ///    `aux::is_valid_tracker_url` — an http/https/udp scheme and an
    ///    LDH-valid host (src/parse_url.cpp:253-273). `lt-selftest.invalid`
    ///    satisfies both.
    ///  - the torrent's constructor turns those into announce entries with
    ///    `source_magnet_link` and the parsed tier, with NO requirement that
    ///    metadata exist (src/torrent.cpp:397-412).
    ///  - `torrent_handle::trackers()` returns them (src/torrent_handle.cpp:1051).
    ///
    /// So the expected list is a deterministic fact about the STRING that was
    /// added, not about anything on the network. Nothing else can append to it
    /// either: `announce_entry::tracker_source::source_tex` is declared but has
    /// zero uses anywhere in `src/`, so this libtorrent never learns trackers
    /// from peers.
    ///
    /// `.invalid` is reserved (RFC 6761) and cannot resolve, so if libtorrent
    /// does attempt an announce in the background it fails instantly and locally
    /// rather than reaching a real tracker. Correction-note route (a) — a
    /// fixture with a genuine announce URL, e.g. `sample.torrent`'s
    /// `udp://tracker.opentracker.com` — would make the selftest talk to a real
    /// tracker, which is what the suite must not do.
    ///
    /// ## Three checks
    ///  1. `trackers` — the magnet's tracker list is EXACTLY the two `tr=` URLs
    ///     at tiers 0 and 1, in that order (libtorrent keeps its announce list
    ///     tier-ordered, src/tracker_list.cpp:70-95).
    ///  2. `tracker-list-empty` — `test1.torrent`, which has no announce key,
    ///     answers with an EMPTY list rather than nil or an invention. Paired
    ///     with check 1 the two are non-vacuous in both directions: an
    ///     implementation that always returns one list, or that always returns
    ///     none, fails one of them.
    ///  3. `peers-call-ok` — `peers()` succeeds for both torrents, and every
    ///     peer it does return has a well-formed record.
    ///
    /// ## DELIBERATE omissions, reported rather than papered over
    ///  - **No assertion requires a peer to exist.** Per the real-torrent
    ///    caveat (decisions.md) a torrent may have zero peers forever, so the
    ///    counts are printed as evidence and never asserted. What check 3 does
    ///    assert is that the call is answered rather than refused, and that any
    ///    peer present is well formed (an address that is empty or `host:port`,
    ///    progress in 0.0...1.0, non-negative rates, a non-empty flags string).
    ///    That sub-assertion is therefore conditional on a peer existing; it
    ///    cannot fail spuriously when the list is empty.
    ///  - **`TorrentTracker.state` is printed, not asserted.** Its value depends
    ///    on whether libtorrent has attempted an announce yet, and endpoints
    ///    (hence any message or error) are only created inside
    ///    `torrent::announce()` — so asserting a particular state would encode a
    ///    timing guess, the same trap 2f's `isActive` assertion and 2g's
    ///    `wantedSize` assertion hit. Both torrents are added paused here, which
    ///    makes the likely value the empty "not yet known" string, but "likely"
    ///    is not a fact and is not asserted.
    ///
    /// Threading: no @MainActor delivery is asserted, so this scenario uses the
    /// DispatchSemaphore bridge like session/addremove/status/files.
    static func peersScenario(_ scenario: String) -> Bool {
        // The two trackers this scenario's magnet declares. Both live on the
        // reserved .invalid host so that a background announce attempt cannot
        // leave the machine.
        let trackerA = "http://lt-selftest.invalid/announce"
        let trackerB = "http://lt-selftest.invalid/announce2"
        // The alpine info-hash from plan.md step 5, so this scenario exercises
        // the same add path as `addremove` — plus the two tr= parameters.
        let magnet = "magnet:?xt=urn:btih:F6A86EEE64D65F3F970F22F64E584DFBF3A76D84"
            + "&dn=alpine-standard-3.24.1-x86_64.iso"
            + "&tr=" + trackerA
            + "&tr=" + trackerB

        guard let fixtureDir = ProcessInfo.processInfo.environment["LT_FIXTURE_DIR"] else {
            report(scenario, "fixture-dir", passed: false,
                   detail: "LT_FIXTURE_DIR not set — run via scripts/run-selftest.sh")
            return false
        }
        let fixtureURL = URL(fileURLWithPath: fixtureDir)
            .appendingPathComponent("test1.torrent")

        let engine = LibTorrentEngine()
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("lt-selftest-peers-\(UUID().uuidString)", isDirectory: true)

        let outcome = SyncFlag()
        let semaphore = DispatchSemaphore(value: 0)
        Task {
            defer { semaphore.signal() }
            var ok = true
            do {
                try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
                let settings = SessionSettings(savePath: tempDir, resumeDirectory: tempDir)
                try await engine.start(settings: settings)

                // paused: true — everything asserted below comes from parsing the
                // magnet string and the .torrent file, not from announcing, so
                // there is no reason for this scenario to generate tracker
                // traffic for a URL it invented itself.
                let options = TorrentAddOptions(savePath: tempDir, paused: true)
                let magnetID = try await engine.addMagnet(link: magnet, options: options)
                guard let magnetTorrent = await engine.torrent(id: magnetID) else {
                    report(scenario, "execution", passed: false, detail: "magnet not visible")
                    ok = false
                    await engine.stop()
                    outcome.value = ok
                    return
                }
                let fixtureID = try await engine.addTorrent(
                    data: try Data(contentsOf: fixtureURL), options: options)
                guard let fixtureTorrent = await engine.torrent(id: fixtureID) else {
                    report(scenario, "execution", passed: false, detail: "fixture not visible")
                    ok = false
                    await engine.stop()
                    outcome.value = ok
                    return
                }

                // Each check owns its own do/catch: a query that THROWS must fail
                // its own named check, not abort the scenario under a generic
                // "execution" line. That keeps a broken implementation pointing at
                // the member that broke rather than at "the scenario failed".

                // ---- (1) trackers -------------------------------------------------
                do {
                    let magnetTrackers = try await magnetTorrent.trackers()
                    let urlsOK = magnetTrackers.map(\.announceURL) == [trackerA, trackerB]
                    let tiersOK = magnetTrackers.map(\.tier) == [0, 1]
                    let trackerOK = magnetTrackers.count == 2 && urlsOK && tiersOK
                    // Element detail built OUTSIDE the interpolations below: Swift's
                    // interpolation parser cannot nest one interpolation inside
                    // another (the piece-2g lesson).
                    let magnetTrackerText = magnetTrackers
                        .map { "\($0.announceURL)@tier\(String($0.tier)) state=\"\($0.state)\"" }
                        .joined(separator: " ")
                    let magnetURLText = magnetTrackers.map(\.announceURL).joined(separator: ",")
                    let magnetTierText = magnetTrackers
                        .map { String($0.tier) }.joined(separator: ",")
                    report(scenario, "trackers", passed: trackerOK,
                           detail: "id=\(magnetID) count=\(magnetTrackers.count) expected=2 "
                                 + "urls=[\(magnetURLText)] expected=[\(trackerA),\(trackerB)] "
                                 + "tiers=[\(magnetTierText)] expected=[0,1] "
                                 + "entries=[\(magnetTrackerText)]")
                    ok = ok && trackerOK
                } catch {
                    report(scenario, "trackers", passed: false,
                           detail: "id=\(magnetID) query threw: \(error)")
                    ok = false
                }

                // ---- (2) tracker-list-empty ---------------------------------------
                do {
                    let fixtureTrackers = try await fixtureTorrent.trackers()
                    let emptyOK = fixtureTrackers.isEmpty
                    let fixtureTrackerText = fixtureTrackers
                        .map { "\($0.announceURL)@tier\(String($0.tier))" }
                        .joined(separator: " ")
                    report(scenario, "tracker-list-empty", passed: emptyOK,
                           detail: "id=\(fixtureID) count=\(fixtureTrackers.count) expected=0 "
                                 + "fixture=test1.torrent has no announce key "
                                 + "entries=[\(fixtureTrackerText)]")
                    ok = ok && emptyOK
                } catch {
                    report(scenario, "tracker-list-empty", passed: false,
                           detail: "id=\(fixtureID) query threw: \(error)")
                    ok = false
                }

                // ---- (3) peers-call-ok --------------------------------------------
                // Both calls must be ANSWERED. Neither list is required to be
                // non-empty; the counts are evidence, not assertions.
                do {
                    let magnetPeers = try await magnetTorrent.peers()
                    let fixturePeers = try await fixtureTorrent.peers()
                    let allPeers = magnetPeers + fixturePeers
                    let peerSane = allPeers.allSatisfy { peer in
                        (peer.address.isEmpty || peer.address.contains(":"))
                            && (0.0...1.0).contains(peer.progress)
                            && peer.downloadRate >= 0
                            && peer.uploadRate >= 0
                            && !peer.flags.isEmpty
                    }
                    let peerText = allPeers
                        .map { "\($0.address) client=\"\($0.client)\" flags=\($0.flags) progress=\($0.progress)" }
                        .joined(separator: " ")
                    report(scenario, "peers-call-ok", passed: peerSane,
                           detail: "magnetListed=\(magnetPeers.count) fixtureListed=\(fixturePeers.count) "
                                 + "wellFormed=\(peerSane) peers=[\(peerText)]")
                    ok = ok && peerSane
                } catch {
                    report(scenario, "peers-call-ok", passed: false,
                           detail: "query threw: \(error)")
                    ok = false
                }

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
}
