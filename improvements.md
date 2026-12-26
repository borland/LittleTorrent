# LittleTorrent

LittleTorrent is a native macOS BitTorrent client being built from scratch in **Swift + SwiftUI**. It exists because existing clients fail on two axes: Transmission (ugly UI; hangs 30+ s on quit) and qBittorrent (janky cross-platform Qt UI). The goal is a polished, first-class Mac app with a battle-tested torrent core, running as a **single self-contained in-process app** — no daemons, gone the instant you quit.

This file is a **checkpoint.** Read it together with `decisions.md`.

**Decision-tracking rule:** `decisions.md` is the authoritative record. Whenever **the user** makes a decision, append it there with a concise rationale. This plan summarizes state and next steps; `decisions.md` holds the durable log. Do not re-litigate decisions already recorded there.

## Done so far

- Researched core-engine options and chose **libtorrent compiled from source**. Rejected: swift-torrent, libtransmission, write-our-own, Homebrew libtorrent, existing Swift wrappers, Canopy-as-foundation (full rationale in `decisions.md`).
- Dev environment (Swift + Xcode, macOS arm64) verified working.
- Investigated **Canopy** → reference only; not a foundation or an app (unlicensed, unproven, Homebrew-dependent, qBittorrent-style UI).
- Verified **libtorrent does not vendor its own build dependencies.**
- Cloned **libtorrent RC_2_1** (v2.1.3, commit `f842b09`) into `vendor/libtorrent`.
- **Resolved the build/vendoring strategy** (verified against source, full rationale in `decisions.md`):
  - **Crypto = built-in, no OpenSSL vendored.** CommonCrypto SHA-1 on macOS (auto-selected); MSE/PE peer-protocol encryption (the hard requirement) is fully in-tree — RC4 in `src/pe_crypto.cpp` + Boost.Multiprecision DH fallback. Known limitations: no `https://` tracker announces, no BT-over-SSL; BoringSSL can be vendored later as a compile-time switch if ever needed.
  - **Boost = headers-only** (≥ 1.69: everything libtorrent uses is header-only; CMake links `Boost::headers`). Vendor the `boost/` tree from a pinned official release.
  - **CMake** builds libtorrent as a **static library** — pinned v4.5.2 tarball fetched by a committed script into gitignored `.cache/` (verified: Xcode 27.2 does *not* ship CMake); tests/examples/tools/python-bindings/webtorrent OFF.
- **App architecture decided**: Swift UI interacts only through `TorrentEngine` protocol(s) — a swappable engine abstraction (initial: libtorrent + CommonCrypto; future: home-grown or libtorrent+OpenSSL engine; portable shape for a Windows app with a different UI layer). Full rationale in `decisions.md`.

## Improvement and Bug Fixing

The requirements in this file were added by the user. Unlike other parts of the plan we do not decompose them; we work through them one at a time, sequentially, with this loop per requirement:

1. **Implement** — launch an implementation subagent. It verifies its own work (builds, tests, done-criteria checks) as part of executing the requirement; **no separate verification task is launched**.
2. **Review** — once implementation is done, launch a review subagent to check the code changes and **implement its fixes**.
3. **Checkpoint** — the orchestrator commits the result to main and marks the requirement done below.

New requirements may be added by the user while a subagent is running, so when one subagent completes, reload this file to see if it has changed underneath you.

When each requirement is completed, mark it done.

## Notes

**Fixtures (user, 2026-12-24) — public torrents from linuxtracker.org:**
- **Primary: `alpine-standard-3.24.1-x86_64.iso`** — info-hash `F6A86EEE64D65F3F970F22F64E584DFBF3A76D84`
    - torrent file: https://linuxtracker.org/torrents/f6a86eee64d65f3f970f22f64e584dfbf3a76d84/download/
    - magnet: `magnet:?xt=urn:btih:F6A86EEE64D65F3F970F22F64E584DFBF3A76D84&dn=alpine-standard-3.24.1-x86_64.iso`
- **Secondary — only if extra confidence is needed: `debian-13.8.0-arm64-netinst.iso`** — info-hash `44F71FBAAB6C1D4293944613B83E93DA21E7A92E`
    - torrent file: https://linuxtracker.org/torrents/44f71fbaab6c1d4293944613b83e93da21e7a92e/download/
    - magnet: `magnet:?xt=urn:btih:44F71FBAAB6C1D4293944613B83E93DA21E7A92E&dn=debian-13.8.0-arm64-netinst.iso`

**Caveat (user): these are real torrents.** Seed/peer availability is **not guaranteed** and download duration is **unknown**. A test that stalls or reports zero peers is not evidence of a bug — assertions must tolerate "no peers yet" and must not require completion within a fixed timeout. Start with alpine; escalate to debian only when more confidence is wanted.


### Requirements (user, 2026-12-26 — verbatim)

- ✅ **DONE 2026-12-26** — "When I close the application's main window, I want downloads to continue in the background. When I click the app icon in the dock re-launch the main window, it should show me the existing state (currently you get a blank window which has lost track of things)"
    - Root cause: window-scoped composition — the view held the view model in `@State` and bootstrapped a fresh engine per window appearance. Fixed at source: process-wide `AppSessionHolder` singleton (house pattern, cf. `ScriptingAEForwarder.shared`); the view is a thin observer. 5 new XCTest cases; build + 83 XCTest + 15/15 selftest green; `Engine/` freeze intact.

- ✅ **DONE 2026-12-26** — "You can't select rows in the list. Allow for multiple selections, and actions that can apply to multiple (e.g. stop/start/pause/remove/remove-with-files) should work for it"
    - Root cause: `List` had no `selection:` binding (macOS renders rows non-selectable without one). Fixed: selection binding (cmd/shift/cmd-A native), selection-aware context-menu actions (row-in-selection → whole visible selection, else that row), Pause action added (was missing entirely; bare queue-respecting pause, distinct from Stop's hard-stop). 13 new XCTest cases; build + 96 XCTest + 15/15 selftest green; `Engine/` freeze intact; review pass fixed 3 doc-contract issues.
    - Known UX consequence (reviewer-flagged, not actioned): after a bare Pause the torrent reads `.queued` → `isActive == false`, so Stop is disabled on a just-paused torrent (pre-existing enablement rule; fixing it would need frozen-`Engine/` or row-model changes — candidate follow-up requirement).

- ✅ **DONE 2026-12-26** — "Known pre-existing defect, recorded not actioned: rejected standard Apple events poison the custom 'LTor' AE surface**:. This is recorded in the decision track by accident. I want you to fix the issue (updating the decisions afterwards) so we can use applescript for testing the app interactively.
    - Root cause (behavioral): Cocoa's built-in sdef-driven scriptability fallback runs for AE (class,id) pairs with NO registered handler, corrupting NSAppleEventManager dispatch state so registered handlers stop receiving events (`missing value` until restart). A succeeding fall-through poisons too; re-asserting `setEventHandler` heals.
    - Fix: `ScriptingAEDispatchHeal` — swizzle of `dispatchRawAppleEvent:withRawReply:handlerRefCon:` (captured-IMP pass-through) re-asserts the forwarder registration after every dispatch; idempotent, install-once at launch, safe no-op on lookup failure. Review pass added a mutation-proofed test pinning the install path in the hosted test process.
    - Verified: osascript gauntlet (4 poison classes interleaved with the full custom surface — all healthy, -1708/-1728 semantics preserved); XCTest 101/0; 15/15 selftests; `Engine/` freeze intact. decisions.md entry updated to FIXED. Standard commands still reject -1708 — that is the NEXT requirement (standard-suite support).

- ✅ **DONE 2026-12-26** — "Implement Apple events standard-suite support. The app's sdef declares no standard suite, so standard commands (`close window 1`, `count windows`, etc.) are rejected with -1708. Implement the standard suite (at minimum: windows — count/close — plus application-level commands that make sense for this app, e.g. activate) so the app can be driven interactively via AppleScript. User decision 2026-12-26: the AE-poison fix's scope guard correctly deferred this as a product decision; the decision is now made — implement it. Sequence: AFTER the AE-poison fix completes."
    - Implementation: new `ScriptingStandardAEHandler` — a Carbon `AEInstallEventHandler` layer (third registration beside the forwarder and the dispatch heal; bypasses NSAppleEventManager dispatch) handling core/'cnte' (`count windows`) and core/'clos' (`close window 1`). Countable windows = visible-or-miniaturized, not sheet-parented, not panels; front-to-back ordering via pid-filtered CGWindowList with NSApp.windows creation order as tiebreak. Error contract: -1708 malformed/foreign, -1728 bad window index.
    - sdef deliberately UNCHANGED: osascript compiles standard-suite commands from the language's own standard-suite definitions; the sdef honestly declares only the LTor suite (bundle==source identity verified). `activate` is handled by Launch Services and sends NO Apple event at all — no app code involved (dispatch-breakpoint verified).
    - Req-1 intact, verified live: closing the last window does NOT quit the app; reopening restores state on the same process.
    - Verified: 118 XCTest / 0 failures (+17 new, mutation-proofed — implementer 11/11 + reviewer 3/3 mutations caught); 15/15 selftests; osascript gauntlet (count/close/activate, foreign-class -1708/-1728 rejections with the custom LTor surface healthy before AND after — heal regression clean); `Engine/` freeze intact. Review pass voided the implementer's interactive claims (corrupt/stale bundle) and re-ran the entire gauntlet itself; one comment-only doc fix correcting the req-3 `activate`/'acrt' misattribution (see `decisions.md`).

- ✅ **DONE 2026-12-26** — "App state should survive a quit/restart. A partially downloaded torrent should remember it's state (e.g. downloading/seeding/paused) and pick that back up after restart."
    - Mechanism: app-owned atomic JSON `library.json` in the engine's resume directory (one persistence home beside the engine's `session-state.dat` + `<id>.resume` blobs); re-add at launch uses ONLY the frozen Engine surface (`TorrentAddOptions.resumeData`, `Torrent.saveResumeData()`, `TorrentEngine.saveSessionState()`). Deliberately not UserDefaults — decisions.md records that cfprefsd write timing is not accelerable, while a plain file write is complete when the call returns.
    - Persists per torrent (in add order): id, source (exact .torrent bytes or magnet), savePath, name, paused, autoManaged. Membership + state flags mirrored on every add/remove/start/stop/pause (crash loses only changes since the last mutation); quit path does a full snapshot + fresh bounded blob saves + session state (`.terminateLater` → main-actor persist → reply; measured 0.16–0.33 s, no hang). Restore guarded off the test path (F12 discipline).
    - Review pass fixed 2 CRITICAL findings: (1) **magnet-restore progress loss** — `LTSession.mm` called bare `save_resume_data()` without `save_info_dict`, so blobs never embedded the info dict, and `-addMagnet:` ignored the magnet URI when resumeData was present → magnet torrents restored at 0.0% despite real progress. Fixed in **Bridge** (the libtorrent implementation behind the frozen protocol — `Engine/` protocol surface byte-identical, diff empty), pinned by a resume-scenario `4:infod` blob assertion. (2) **quit-path test-guard hole** — `applicationShouldTerminate` guarded only on `LT_SELFTEST`, but hosted XCTest runs the REAL app, so a test-process termination would persist into the user's real resume directory (empirically proven during mutation testing); now guarded on `PreferencesHolder.isTestPath` + a mutation-caught regression test.
    - Verified: XCTest 141/0 (+23); selftests 16/16 (new `library` scenario — registry is now 16; historical step docs stating 15 are records as of their writing); interactive gauntlet: alpine magnet stopped at 23.2% → real osascript quit → fresh relaunch restores same id/name/**23.2%**/Paused → Start continues from that progress (no re-check-from-zero); mutations 11/11 implementer + 4/4 reviewer caught, restores sha-verified; cleanup restored the resume dir to its pre-test state.

- ✅ **DONE 2026-12-26** — "Trim the self-tests; do another pass at the self-tests and move anything that can be done in fast XCtests over there. Then, only keep a small number of happy-path tests in the Self-Test, we don't want them to take too long, as slow test iteration slows everything else down."
    - Registry 16 → **6 scenarios** (session, addremove, alerts, resume, scriptingeA, library) — the ones that genuinely need the real app process / real libtorrent / real AE dispatch. Selftest suite wall time 8.0s → ~2.1–5.2s (addremove gained a review-added 1s stability window); XCTest 141 → **147/0** (+6 fast unit tests: AppEnvironmentTests ×4, engine-event wake-up, polling-timer fires).
    - Retired scenarios went to three documented destinations (taxonomy in SelfTest.swift's header): pure app-layer logic → XCTest; real-engine facts still proven by retained scenario legs (status snapshot facts + per-add savePath echo + deleteFiles:false keep-files leg folded into addremove; deleteFiles:true leg in scriptingeA check 6); **dead bridge surface dropped, not migrated** — peers()/trackers(), files() file-count leg, speed-limit/queue-position — grep-verified no UI/Scripting callers (positive controls recorded in the comment; filePriorities/setFileSelection/pieceStatus stay exercised by resume).
    - Review pass found and fixed one REAL coverage gap: the deleteFiles:false keep-files-on-disk leg was retired without migration (the only integration pin of the conditional in LTSession.mm removeTorrent) — re-added to addremove as `remove-keeps-files` (4-file fixture at exact sizes, mutation-proven: forcing always-delete fails exactly that check). Plus 4 stale-comment/cross-reference fixes.
    - Verified: build green; XCTest 147/0 (3 independent runs); all 6 scenarios exit 0, 23 PASS lines / 0 FAIL; mutations 6/6 implementer + 5/5 reviewer caught, restores sha-verified; `Engine/` freeze intact (diff vs c66f74f empty); UI boundary clean.

- ✅ **DONE 2026-12-26** — "Look at /Users/orion/PersonalDev/MacBookLibConnect/build.sh as a reference, and make sure we have an equivalent which can build a release version of the app (including fetching dependencies) with appropriate code signing that I can run again in future."
    - New `scripts/build-release.sh` (house scripts/ layout; reference's root-level convention deliberately not copied): Step 0 prerequisites → 1 checksum-verified pinned-dep fetches (skip-if-present) → 2 libtorrent static lib via build-engine.sh → 3 xcodegen generation (project.yml SSOT, never touched) → 4 Release xcodebuild with `CODE_SIGN_IDENTITY="$SIGN_IDENTITY"` into an ISOLATED `build/ReleaseDerivedData` (Debug flow untouched) → 5 `codesign --verify --deep --strict` (build output AND the stable copy) + identity print + ditto to `build/LittleTorrent.app` + timed banner. cwd-independent; idempotent (19s warm / 4s cached).
    - Signing: **ad-hoc default** (matches project.yml's existing `CODE_SIGN_IDENTITY: "-"` and the recorded non-sandboxed/no-entitlements posture), overridable per-invocation via `LT_CODE_SIGN_IDENTITY` (e.g. a Developer ID identity) — command-line only, project.yml untouched. Verify-only (no re-sign step) so a wrong-identity build can't silently pass: a bogus identity fails loudly at the build step (exit 65) with the stable copy proven byte-identical afterwards. Review pass fixed two low findings: a dead `.git` disjunct in the Step 0 check (≡ directory existence; submodule checking is build-engine.sh's job) and verify now also covers the stable copy the operator actually runs.
    - Verified: release runs from /tmp (cwd-independence) + idempotence re-run; `codesign -dvvv` → Identifier=com.littorrent.LittleTorrent, Signature=adhoc; Release image NOT split (single 8.9MB executable); launch + AE surface (`count torrents` envelope, `count windows` 1) + clean AE quit; Debug build + session/addremove scenarios + XCTest 147/0 all green; Engine freeze diff vs c66f74f empty; project.yml untouched. Developer ID/hardened-runtime/notarization deliberately out of scope — future route documented in the script header (needs a product decision + entitlements file; see `decisions.md`).

- Move the "Filter by name" textbox to the right block of controls, before the all/active/downloading combo

- "The main list should have column headers, with columns for Name, Status (seeding/active/etc), Progress". I also want to see download/upload speeds in the list view, as well as connected peer/seed counts

- Add a button to the settings dialog to register the app as the default handler for magnet links and .torrent files

- "There should be a "Properties" or "Info" option, via context menu and also a toolbar button. When one torrent is selected, invoking properties should bring up a sub-window which shows information about the download. I want the name, download location, contents (files/names/sizes/etc), and two grids showing the downloaded piece status and piece availability. Downloaded pieces should be green, non-downloaded ones should be white, and add other colors for other statuses if libtorrent has them. If libtorrent gives us availability, then a piece-availability grid would be the second one. If not, drop it"

- "What is "Add Order" in the sort order dropdown? It doesn't seem to do anything so we should remove it or give it a more explanatory name"

- Stop must work on a just-paused torrent. After a bare Pause, libtorrent reports the torrent `.queued` (paused && autoManaged), and `.queued` maps to `isActive == false` (`app/Sources/Engine/TorrentStatus.swift`), so the pre-existing enablement rule DISABLES Stop on a torrent the user just paused — they must Start it again before hard-Stopping. Fix the enablement/semantics so Stop applies to paused torrents. (Flagged by the req-2 review; user approved the Engine-surface change needed, 2026-12-26 — see `decisions.md`.)