# LittleTorrent — Improvements Backlog

## Orchestrator bootstrap — read this first in a clean session

You are the **orchestrator** for LittleTorrent (native macOS Swift+SwiftUI BitTorrent client, vendored libtorrent static lib, single self-contained in-process app), working from the repo root. Your role is **coordination only**: launch subagents for the work, make the git commits to `main`, and keep this backlog current. You do not do implementation detail work yourself. Read both files before acting; `decisions.md` (sibling file in `agent-instructions/`) records **USER decisions only** and governs where they conflict. Commits carry NO attribution trailer — the user is the sole author (see `decisions.md`).

**Loop per requirement below — sequential, one at a time:**
1. **Implement** — launch an implementation subagent with a precise brief: the requirement verbatim, established context from `decisions.md`, and the house discipline below. It self-verifies (build/XCTest/selftests); no separate verification task is launched.
2. **Verify** — launch a code-only verifier subagent to review the diff and **implement fixes for code problems it finds**; no extra external/adversarial testing, no functionality changes (user decision 2026-12-27, `decisions.md`).
3. **Checkpoint** — commit to `main`, mark the requirement ✅ DONE below per the writing rule, and append to `decisions.md` **only if the user made a decision during that requirement**. **Reload this file after every subagent completion** — the user edits it live.

**Checkpoint writing rule:** each ✅ DONE entry keeps the user's verbatim request plus a high-level summary — root cause, the fix, and anything the user should know (residuals, pending user-eyeball items). No test counts, mutation counts, PASS-line tallies, file counts, sha records, or step-by-step narration; that verification detail is transient and recoverable from git history.

**House discipline (include in subagent briefs):** build via `xcodebuild -project app/LittleTorrent.xcodeproj -scheme LittleTorrent -derivedDataPath build/DerivedData -configuration Debug build`; XCTest via scheme `LittleTorrentTests`; selftests via `./scripts/run-selftest.sh <scenario>` — 6 scenarios (session, addremove, alerts, resume, scriptingeA, library). `/usr/bin/grep` only (bare grep silently fails). Positive-evidence-only reporting (every negative claim needs a positive control). Comments are contract (stale docs = finding). The `Engine/` protocol surface is frozen except bug fixes and authorizations recorded in `decisions.md`. Tests never touch the real resume dir or real app state. TCC blocks agent screenshots/UI scripting — structural proof plus user-eyeball is the standard. Routine mechanical runs (builds/test sweeps) may be delegated to `qwen4-low`.

## Notes

**Fixtures (user, 2026-12-24) — public torrents from linuxtracker.org:**
- **Primary: `alpine-standard-3.24.1-x86_64.iso`** — info-hash `F6A86EEE64D65F3F970F22F64E584DFBF3A76D84`
    - torrent file: https://linuxtracker.org/torrents/f6a86eee64d65f3f970f22f64e584dfbf3a76d84/download/
    - magnet: `magnet:?xt=urn:btih:F6A86EEE64D65F3F970F22F64E584DFBF3A76D84&dn=alpine-standard-3.24.1-x86_64.iso`
- **Secondary — only if extra confidence is needed: `debian-13.8.0-arm64-netinst.iso`** — info-hash `44F71FBAAB6C1D4293944613B83E93DA21E7A92E`
    - torrent file: https://linuxtracker.org/torrents/44f71fbaab6c1d4293944613b83e93da21e7a92e/download/
    - magnet: `magnet:?xt=urn:btih:44F71FBAAB6C1D4293944613B83E93DA21E7A92E&dn=debian-13.8.0-arm64-netinst.iso`

**Caveat (user): these are real torrents.** Seed/peer availability is **not guaranteed** and download duration is **unknown**. A test that stalls or reports zero peers is not evidence of a bug — assertions must tolerate "no peers yet" and must not require completion within a fixed timeout. Start with alpine; escalate to debian only when more confidence is wanted.

## Requirements

Requirements below were added by the user; work through them one at a time per the loop above — they are not decomposed.

### Requirements (user, 2026-12-26 — verbatim)

- ✅ **DONE 2026-12-26** — "When I close the application's main window, I want downloads to continue in the background. When I click the app icon in the dock re-launch the main window, it should show me the existing state (currently you get a blank window which has lost track of things)"
    - Root cause: window-scoped composition — the view held the view model in `@State` and bootstrapped a fresh engine per window appearance. Fix: process-wide `AppSessionHolder` singleton (house pattern); the view is a thin observer.

- ✅ **DONE 2026-12-26** — "You can't select rows in the list. Allow for multiple selections, and actions that can apply to multiple (e.g. stop/start/pause/remove/remove-with-files) should work for it"
    - Fix: selection binding on the List (cmd/shift/cmd-A), selection-aware context-menu actions, and a Pause action (was missing entirely). Review-flagged consequence — Stop disabled on a just-paused torrent — later fixed by its own requirement below.

- ✅ **DONE 2026-12-26** — "Known pre-existing defect, recorded not actioned: rejected standard Apple events poison the custom 'LTor' AE surface**:. This is recorded in the decision track by accident. I want you to fix the issue (updating the decisions afterwards) so we can use applescript for testing the app interactively."
    - Root cause: Cocoa's built-in sdef-driven scriptability fallback runs for AE pairs with no registered handler and corrupts NSAppleEventManager dispatch state, so registered handlers stop receiving events. Fix: `ScriptingAEDispatchHeal` — a swizzle that re-asserts the forwarder registration after every dispatch.

- ✅ **DONE 2026-12-26** — "Implement Apple events standard-suite support. The app's sdef declares no standard suite, so standard commands (`close window 1`, `count windows`, etc.) are rejected with -1708. Implement the standard suite (at minimum: windows — count/close — plus application-level commands that make sense for this app, e.g. activate) so the app can be driven interactively via AppleScript. User decision 2026-12-26: the AE-poison fix's scope guard correctly deferred this as a product decision; the decision is now made — implement it. Sequence: AFTER the AE-poison fix completes."
    - Fix: `ScriptingStandardAEHandler` — a Carbon `AEInstallEventHandler` layer handling `count windows` and `close window 1`. The sdef is deliberately unchanged (osascript compiles standard-suite commands from the language's own definitions); `activate` is handled by Launch Services and sends no Apple event at all.

- ✅ **DONE 2026-12-26** — "App state should survive a quit/restart. A partially downloaded torrent should remember it's state (e.g. downloading/seeding/paused) and pick that back up after restart."
    - Mechanism: app-owned atomic `library.json` in the engine's resume directory; re-add at launch uses only the frozen Engine surface. Deliberately not UserDefaults (cf. `decisions.md`). Review fixed two critical findings: magnet-restore progress loss (resume blobs never embedded the info dict) and a quit-path test-guard hole that could persist into the user's real resume dir from a test process.

- ✅ **DONE 2026-12-26** — "Trim the self-tests; do another pass at the self-tests and move anything that can be done in fast XCtests over there. Then, only keep a small number of happy-path tests in the Self-Test, we don't want them to take too long, as slow test iteration slows everything else down."
    - Registry cut to 6 scenarios — only what genuinely needs the real app process / libtorrent / AE dispatch. Pure app-layer logic moved to XCTest; dead bridge surface dropped after grep-proof of no callers; one real coverage gap (keep-files-on-disk leg) re-added to a retained scenario.

- ✅ **DONE 2026-12-26** — "Look at /Users/orion/PersonalDev/MacBookLibConnect/build.sh as a reference, and make sure we have an equivalent which can build a release version of the app (including fetching dependencies) with appropriate code signing that I can run again in future."
    - New `scripts/build-release.sh`: checksum-verified pinned-dep fetches → libtorrent static lib → xcodegen generation → Release xcodebuild into an isolated DerivedData → `codesign --verify` + stable copy to `build/LittleTorrent.app`. Ad-hoc signing by default (matching project.yml), overridable via `LT_CODE_SIGN_IDENTITY`. Developer ID/hardened-runtime/notarization deliberately out of scope — future product decision.

- ✅ **DONE 2026-12-26** — "Move the "Filter by name" textbox to the right block of controls, before the all/active/downloading combo"
    - One-file toolbar placement change: the textbox joined the automatic trailing block, which now reads [Filter] → [status combo] → [Sort] → [+]. User-eyeball: the trailing block now packs 4 items against minWidth 480 — possible ⋯ overflow at minimum width.

- ✅ **DONE 2026-12-26** — "The main list should have column headers, with columns for Name, Status (seeding/active/etc), Progress. I also want to see download/upload speeds in the list view, as well as connected peer/seed counts"
    - Fix: `TorrentListHeaderView` pinned above the list; speeds/peers rendered as a per-row caption line (the requirement names exactly three columns, and minWidth 480 leaves no room for more). No Engine change — the frozen surface already carried the data; the gap was the row model dropping it. User-eyeball: sticky-header alignment.

- ✅ **DONE 2026-12-26** — "Add a button to the settings dialog to register the app as the default handler for magnet links and .torrent files"
    - Mechanism: `NSWorkspace.setDefaultApplication…` APIs are asks, so the honest contract is ask-then-read-back and report what is actually true; the app declares its own exported UTI for `.torrent` (none exists systemically). Opened URLs route through `TorrentOpenRouter` into the existing add path. The button can only under-claim. User items: residual `.torrent` default points at the Debug bundle (product decision: keep / move / unset); cold-launch-via-opened-item may show no window until the Dock icon is clicked.

- ✅ **DONE 2026-12-26** — "There should be a "Properties" or "Info" option, via context menu and also a toolbar button. When one torrent is selected, invoking properties should bring up a sub-window which shows information about the download. I want the name, download location, contents (files/names/sizes/etc), and two grids showing the downloaded piece status and piece availability. Downloaded pieces should be green, non-downloaded ones should be white, and add other colors for other statuses if libtorrent has them. If libtorrent gives us availability, then a piece-availability grid would be the second one. If not, drop it"
    - Availability grid dropped per the requirement's own escape hatch — the frozen surface exposed no real availability data then (later added; see the availability-grid-redux entry). Two-color piece grid (green present / white absent); enablement = exactly one selection; single `Window` scene. User-eyeball: visual rendering.

- ✅ **DONE 2026-12-26** — "What is "Add Order" in the sort order dropdown? It doesn't seem to do anything so we should remove it or give it a more explanatory name"
    - "Add Order" is `RowSort.none`, which genuinely restores insertion order — it only looked inert because it's also the default, and removal wasn't honest. Renamed the label to "Added Order" ("Date Added" rejected — no timestamp is tracked); enum case and rawValue unchanged, so no persistence churn.

- ✅ **DONE 2026-12-26** — "Stop must work on a just-paused torrent. After a bare Pause, libtorrent reports the torrent `.queued` (paused && autoManaged), and `.queued` maps to `isActive == false` (`app/Sources/Engine/TorrentStatus.swift`), so the pre-existing enablement rule DISABLES Stop on a torrent the user just paused — they must Start it again before hard-Stopping. Fix the enablement/semantics so Stop applies to paused torrents."
    - Fix: `RowPresentation.stopEnabled` redefined to `state != nil && state != .paused`. App-side only — vendored libtorrent verified at source level to already support clearing auto-manage on paused torrents; the user-approved Engine authorization went unused.

- ✅ **DONE 2026-12-26** — "UI glitch. The column headers overlap the toolbar and have a line through the text. They also need some padding/spacing. See /Users/orion/PersonalDev/lt-glitch-1.png"
    - Diagnosis (from pixel-measured analysis of the screenshot): `.safeAreaInset(edge: .top)` failed to inset the header band on this macOS build — it drew across the list/toolbar boundary hairline. Fix: deterministic VStack composition (header, divider, list) with a shared horizontal-padding constant so header and columns align by construction. User-eyeball: rendered result.

- ✅ **DONE 2026-12-26** — "Availability grid redux: The previous request to add an availability grid was blocked because the engine API did not support it, despite LibTorrent having this information behind the scenes. I want you to modify the engine API here, deliberately exempting from the frozen API surface requirement. Add piece availability to the API then implement a grid in the properties page"
    - The first real Engine-surface change — exactly the authorized one: `Torrent.pieceAvailability()` added; the properties page gains an availability grid with 4 fixed absolute-count color bands (a swarm-normalized ramp would hide the absolute scarcity the grid exists to show). Scalar `TorrentStatus.availability` deliberately left at 0.0 — report-not-implement: seeding torrents would read mean-0 as fact, and an O(pieces) walk per high-frequency poll is a hot-path regression.

- ✅ **DONE 2026-12-27** — "Bug: Opening a magnet link (externally via the link handler, not using the UI) caused a second copy of the LittleTorrent main window to open. It didn't always do this though"
    - Root cause (platform-level): SwiftUI creates a NEW scene for external LaunchServices open events that no open scene claims; the documented `.handlesExternalEvents` fix is inert on macOS 27.3. User decision: switch the main scene to a single `Window` — ⌘N multi-window goes away by design. No `.onOpenURL` added — that combination starves the AppKit delegate.

- ✅ **DONE 2026-12-27** — "Enhancement: Create an asset catalog with the file /Users/orion/PersonalDev/LittleTorrent-Icon-512px.png and set it as the app icon. Copy that file into the catalog as appicon_256x256@2x.png. Don't make resized variants of the icon, just use that one and let macOS deal with it."
    - New `app/Assets.xcassets` with exactly the one 512px image (no resized variants, per instruction); project.yml (SSOT) wired and regenerated; actool accepted the single-slot set with zero diagnostics. Note: macOS caches Dock icons aggressively (`killall Dock` or re-login refreshes).

- ✅ **DONE 2026-12-27** — "Enhancement: Minor Aesthetics":
   - Fix the "Blank Canvas" when the app has nothing in the downloads list with an appropriate ContentUnavailableView
   - Introduce my teal/green accent color #0E8F7B for light mode #25C7A8 for dark mode
   - Introduce a subtle status bar/footer at the bottom showing the total download/upload speed and number of active torrents. Note that this status bar should always show the global state, irrespective of any filters applied to the table.
   - Status pills & SF Symbols: Instead of plain text for Status, use a small colored Label (e.g., teal arrow.down.circle.fill for Downloading, green arrow.up.circle.fill for Seeding, secondary pause.circle.fill for Paused).
    - Empty state: ContentUnavailableView as an overlay on the List (toolbar + drag-to-add survive), with library-empty vs filter-hides-all kept distinct. Accent: exact-hex catalog ColorSet, applied to the main scene via `.tint` — Properties/Settings keep the system accent (one line per scene to extend). Footer aggregates the FULL library, never filtered rows. Pills: exhaustive state switch; the user-named three verbatim, the rest quiet-secondary choices.

- ✅ **DONE 2026-12-27** — "Pin the version of libTorrent to 2.1.3 - https://github.com/arvidn/libtorrent/releases/tag/v2.1.3 and https://github.com/arvidn/libtorrent/commit/87b77c039e98200e0e7625ddc5bdc55b44c7f2c1. Ensure the app builds and all tests pass, but you otherwise don't need to run a verifier subagent for this one"
    - Finding: the old pin `f842b09` was NOT v2.1.3 — it was the RC_2_1 tip, 163 commits past the tag, and the repo docs' "(v2.1.3, f842b09)" label was wrong from the start. Submodule checked out at the real tag commit `87b77c0`; libtorrent rebuilt from scratch; zero app-code edits. Residuals: ~50 historical "@ f842b09" comments left as-is (true-as-history records); `.gitmodules` says `branch = RC_2_1`, so never run `git submodule update --remote` — the gitlink SHA is the pin.

- ✅ **DONE 2026-12-27** — "UI bug: The list column headers aren't resizeable and they aren't sized correctly. They should be given a bit more space by default and be resizeable.
 - the \"Downloading\" text says \"Downloadi...\" because it doesn't have enough room to render.
 - at 100%, the \"%\" drops to a second line because its cell is too small."
    - Route: kept the List and added a custom drag-resizable header (a `Table` migration was rejected — it would force everything back through re-proof). New `TorrentColumnWidths` model is the single source of truth; the new defaults (Status 120 / Progress 144) clear both symptoms, proved arithmetically against live NSFont metrics. User-eyeball: drag feel and rendered defaults.

- ✅ **DONE 2026-12-27** — "Bug: Opening a magnet link when there were three existing transfers caused it to flash in the list then dissapear. But the fourth file did actually download! It's like we added it to an internal list but the UI layer didn't show it. Is LibTorrent holding a queue internally or something? You can change the frozen engine api surface if you need to.
  - Note this may not have anything at all to do with opening magnet links, that's just how I happened to observe it.
  - Note this isn't consistently reproducible. Sometimes it happens when there are five items in the list vs 2 or 3, it doesn't seem strictly related to how many items we have, but maybe something else.
  - Note when I quit the app and restart it, the hidden-but-active file appeared."
    - Root cause (deterministically reproduced): a main-actor reentrancy race in `refreshStatuses()` — the pass iterated a captured copy of `rows` across await suspension points, then assigned back wholesale, squashing or dropping rows added mid-pass; the loss was permanent until relaunch, which also explained the restart reappearance (library.json is written before the squash can land). Answer to the queue question: libtorrent queueing is real but queued torrents remain in the list — it cannot produce a persistent disappearance. Fix: phase-structured restructure under a documented RACE INVARIANT — all awaits quarantined, the merge fully synchronous into the CURRENT rows. Engine authorization unused; the same change cured a latent zombie-resurrection sibling bug.

- ✅ **DONE 2026-12-27** — "Enhancement: Add an \"Open containing folder\" to the right-click menu on the list. Also add a toolbar icon representing this. Pick an appropriate SF symbol."
    - Enablement = any-revealable-target (one pure derivation binding menu + toolbar); the containing folder resolves at invocation (`savePath/<name>` when it exists, else `savePath`); `NSWorkspace.shared.open` — the "OPEN folder" reading; SF symbol "folder". (Superseded by the Reveal-in-Finder rename entry below.)

- ✅ **DONE 2026-12-27** — "Enhancement: Add a setting to prevent the computer from sleeping while <combobox>. The combo should have these options
   - Don't prevent sleep
   - Downloading: Prevent sleep while at least one torrent is in the downloading state
   - Downloading or Seeding"
    - Mechanism: `NSProcessInfo.beginActivity` with `[.background, .idleSystemSleepDisabled]` — the minimum pair that prevents idle system sleep (display may still sleep; the requirement keeps the COMPUTER awake). Semantics: "Downloading" = isActive minus seeding (transitional states count — real disk/network work); "Downloading or Seeding" = exactly the house `isActive` predicate the footer and filter ride. Default "Don't prevent sleep" — power behavior is opt-in. Setting changes take effect immediately via a preferences subscription; the poll is the backstop.

- ✅ **DONE 2026-12-27** — "Enhancement: Set the default initial window width to about 25% larger than whatever it is. This can skip a verify step" *(user exempted the verify step)*
    - "Whatever it is" measured as 900×450 from the app's own persisted window frames → `.defaultSize(width: 1125)` (height unchanged, per scope). Note: AppKit's saved frame OVERRIDES the scene default — to see the new width the user must clear the autosave key (`defaults delete com.littorrent.LittleTorrent "NSWindow Frame main"`); the user's call, it touches user state. Also landed: a comment-only precision fix to the AppPreferences flush() docs.

- ✅ **DONE 2026-12-27** — "Enhancement: Add a LICENSE file at the root of the repo covering our code. We want the MIT license, copyright owned by Orion Edwards. Within the application itself the settings screen should have a button \"Licenses\" which opens a sub-dialog with a big scrollable readonly text view, containing both our app's license, and the licenses of any included components which require it, such as libtorrent. You can put these in a licenses-full.txt file inside the app bundle."
    - Root LICENSE: standard MIT, "Copyright (c) 2026 Orion Edwards". Component audit: libtorrent's aggregated LICENSE + try_signal (BSD-3 — found by the verifier; it compiles into the shipped archive and its notice is not covered by libtorrent's aggregated file) + Boost BSL included; build-time code generators and OS-provided frameworks excluded with rationale. `app/Resources/licenses-full.txt` is the SSOT, bundled via project.yml sources; Settings "View Licenses…" opens a selectable-readonly sheet with an honest failure mode.

- ✅ **DONE 2026-12-27** — "Enhancement: Files should download to ".part" files, which are renamed to the proper filename when 100% complete; We want to stop users opening a half-completed file by accident. If libTorrent is already doing something like this, then we can skip this part. If libtorrent already has this kind of functionality but we haven't switched it on, then we should do so (modify the engine api if you need to). If libtorrent doesn't help us here, then implement the feature by telling it to download to .part files and then we need to do the renaming ourself upon completion."
    - The requirement's decision tree landed on the client-side branch: libtorrent has no built-in partial-file naming to switch on (grep-verified). Primitive: `torrent_handle::rename_file` — persists across restarts via the resume key and is honored by hash-checking and delete. `.part` appended AFTER the extension so macOS won't type the file as media; pure idempotent naming rules recomputed from current names each pass (crash-restart convergence, no extra state). Completion = finished/seeding state, deliberately not progress==1.0 (deselected files can fake full progress). Enforcement is alert-driven, not polled; a rename-failure retry loop was fixed en route. Frozen protocol unchanged.

- ✅ **DONE 2026-12-27** — Idle CPU improvements: Referring back to the previous investigation,
  - 100 ms alert-drain timer: Change this to 200ms and only run the timer when there is at least one active torrent
  - 1 s UI status poll / unconditional rows=merged set: Only update the UI rows which have changed, using equatable already implemented on the data types. Also only run this timer when there is at least one active torrent. If you need to add more equatable things, do it
  - 1 s sleep-prevention poll: Change this to 5 seconds, also only when downloading/downloading-or-seeding, per the configuration setting.
  - Side finding: the Properties window's per-piece have_piece loop is the most expensive query in the codebase: So long as this only happens when the properties window is open, it's fine. Otherwise restructure so it only happens while the window is up.
    - Alert-drain timer 100→200ms, gated on a conservative definitely-idle observation (ambiguous `.queued` stays watched — libtorrent's auto manager can resume it with no user action). UI status poll equality-gated (no churn when nothing changed) and gated on a library-wide non-paused check. Sleep-prevention poll 1→5s, setting-gated. The Properties per-piece loop verified already window-scoped — no restructuring needed (the requirement's own escape hatch). En-route fix for a structurally pre-existing add-time race: a synchronous `.part` naming pass at add time, before the first drain can miss it. No CPU% claimed — structural evidence only; user-eyeball Activity Monitor on an empty/all-stopped library.

- ✅ **DONE 2026-12-27** — "Bug: When you invoke "pause" in the context menu, the item goes to queued. When you invoke "stop" it goes to paused; I would expect a "pause" command to pause a torrent, not re-queue it, and similar for stop. If there isn't a stopped state then you can add one. (Note, if LibTorrent doesn't have stopped, then a Stopped state would represent the case where our application knows about a partially completed torrent, but it has been removed from LibTorrent's view). You can modify the engine API surface here."
    - Root cause: old Stop was a flag-flip only, and libtorrent's auto manager is entitled to un-pause auto-managed torrents. New semantics: **Pause** = clear auto-manage THEN pause (the pause then sticks and reads `.paused`); **Stop** = app-level **Stopped** — save the resume blob, then remove from the engine keeping files; the row reads `.stopped` with zeroed rates. Start-on-Stopped re-adds from the record. Engine change (authorized): `TorrentState.stopped` — exactly the user's note, since libtorrent has no stopped state. Accepted residuals documented in code (e.g. remove-with-files on a stopped row can't delete; stopped rows show 0.0 until Started).

- ✅ **DONE 2026-12-27** — Enhancement: Queue management and limiting.
  - The app only downloads 3 torrents at a time. Others queue. This is the correct default, but I would like this to be controllable in the settings screen.
  - add controls to limit the number of downloading/seeding torrents. Do this with two separate controls, for example we should be able to set a limit of 10 downloading and 1 seeding, or vice versa. We need a nice way to represent "unlimited", which should be the default. You can modify the engine API surface.
    - libtorrent has a native unlimited sentinel (`-1`) and applies limits live. Authorized engine surface: `QueueLimits` + `setQueueLimits`/`queueLimits()` read-back. Defaults: downloads 3 (the user's "correct default"), seeds unlimited. Honesty fix: libtorrent's default `active_limit=500` would silently cap "unlimited" seeds — now passed through. Settings: per-limit Unlimited toggle + Stepper; hard-paused and Stopped torrents never count against a limit. No AE exposure (Scripting untouched).

- ✅ **DONE 2026-12-27** — Enhancement: Add overlays over the dock icon, like Transmission does, showing the global download/upload speeds (if they are non-zero), so I can see if the app is doing anything when it is running but not visible on-screen
    - Mechanism: Transmission's own pattern — a custom NSView over `NSApp.dockTile.contentView` — corroborated across Chromium/Firefox; research found zero open-source use of private dock APIs, so none used. Two-line speed band from the house speed formatter (single source); hidden when both rates are zero (a zero line would state a zero as activity); lazy install so an idle app never touches the dock; cleared and detached at quit; guarded off the test path. User-eyeball: actual Dock rendering with the window closed.

- ✅ **DONE 2026-12-27** — Comment Cleanup pass:
  I want you (the orchestrator) to launch a subagent for each directory in the application, including tests, which should read the files in the directory, and trim any code comments.
  In building the app, a LOT of comments were added. Most of these simply explain what the code is already doing, or they talk about something referencing a particular step or part of the plan. These don't add value.
  We only want comments which explain something that isn't evident from the code itself, such as a comment explaining a call to something that would otherwise be surprising. We don't want references back to the plan or improvements list; those are transient artifacts and the code is long-lived.
    - Per-directory subagents (plus project.yml and the sdef); comments-only throughout, net −2,462 comment lines. The verifier fixed 10 transient refs the sweeps missed and confirmed zero code changes. Pre-existing factually-wrong comments found and corrected during the pass. Residuals left for a user decision: plan refs inside XCTAssert message strings (changing them is a code change).

- ✅ **DONE 2026-12-27** — Final git commit cleanup:
  All the commits in the repo have co-authored by Claude. Rewrite the git history to remove this claude attribution, leaving only myself as the author.
    - `git filter-branch` stripped the `Co-Authored-By: Claude Code` trailer from every commit that carried it; per-commit metadata otherwise byte-identical. No remote exists — local-only. Backup refs kept until the user inspected the rewritten history and confirmed, then deleted. Policy from here: commits carry NO attribution trailer.

- ✅ **DONE 2026-12-28** — "The badge overlay works well but the text is tiny and hard to read. I want it ideally 200% or at least 150% the size it is now"
    - Landed at exactly 150% — the requirement's own floor. 200% is arithmetically infeasible as a band-preserving design (the band would take over the icon); the binding constraint is WIDTH — long rate strings are condensed horizontally to fit, never clipped. New pure `DockBadgeGeometry` enum holds every size. User-eyeball: the real Dock.

- ✅ **DONE 2026-12-28** — "Clicking the "open containing folder" icon seems to actually open the file, at least for a movie file I downloaded, it did. Rename the feature to "Reveal in Finder" rather than "Open Containing Folder"; We want it to open the finder and select the downloaded item(s)"
    - Root cause confirmed: the old resolution opened `savePath/<name>` with `NSWorkspace.open`, which LAUNCHED the file for completed single-file torrents (QuickTime ate the movie). Fix: `activateFileViewerSelecting` on all resolved targets — one Finder window with everything selected; the void return means the alert never claims what Finder did. Renamed throughout (menu title, tooltip, accessibility label, file/enum names). Mid-download single-file torrents reveal the save folder — the `.part` name never matches the canonical row name; documented.

- ✅ **DONE 2026-12-28** — "Fix internal jargon. Some comments in the app refer to "F12 discipline". Replace these, or other comments which require understanding of this repo's specific plan or breakdown, with terms that would make sense to a reader who did not know that jargon."
    - Comments-only: internal plan jargon (F12/F9 refs, orphaned piece labels) replaced with self-contained terms; hash-pin citations to vendored libtorrent kept as historical verification records. String-literal jargon refs (test output/alert text) enumerated and left for a separate user decision — changing them is a code change; scripts/run-selftest.sh labels also report-only (outside the brief).

- ✅ **DONE 2026-12-28** — "Write a README.md file in the repository root. Describe the application, its requirements, and how to use it, using semi-casual concise language which is technically precise. The Readme should have a placeholder for an app screenshot which I will add later. Also add a section telling people/agents how to build it."
    - New root README.md: intro, clearly-delimited screenshot placeholder, what you need (run vs build), using it, and a numbered building section with gotchas for a clean checkout. Every claim traced to a script or source file; the verifier's fixes included making the Apple Silicon requirement evidence-based and correcting toolbar/action wording.

- ✅ **DONE 2026-12-28** — "Move all the working files we used here; plan.md, improvements.md, breakdown-1 through 5 into a folder called agent-instructions so they are out of the repo root. Add a preamble to plan.md explaining that this was the initial buildout plan, and once the app was mature enough that it worked end-to-end, we switched to iterative bugfixes and improvements through improvements.md"
    - Files moved via `git mv` (history preserved) with rename purity proven byte-for-byte; plan.md gained the historical preamble. (Since then `decisions.md` and `breakdown.md` also moved into `agent-instructions/` — this file, decisions.md, plan.md and all breakdown files now live there.)

- ✅ **DONE 2026-12-31** — "Bug: The reveal in finder functionality only opens the folder, it doesn't select the revealed item."
    - Root cause: reveal resolution only knew the canonical name, so a mid-download torrent's `.part` file never matched and it fell back to selecting/opening the save folder. Fix: resolution now queries the `.part` name (via the same `PartFileNaming` the rename pass uses) before the folder fallback, so the partial file gets selected; folder fallback remains only when nothing exists on disk. User-eyeball: Finder selection highlight on a `.part` file.

- Enhancement: I want a toolbar button for start/stop. Start/stop should be one icon which changes state based on the selected torrent(s).

- Enhancement: I want a toolbar button for delete. Delete should remove the torrent from LittleTorrent and keep the downloaded file(s) if they are complete, but if they are .part files they should be removed

- Enhancement: When adding torrents using the + button (either magnet or torrent file) I want the ability to select a non-standard download folder within those dialogs. When torrents are added by other mechanisms they should start in the default folder