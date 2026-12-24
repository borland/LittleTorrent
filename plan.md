# LittleTorrent — Plan & Checkpoint

## Framing

LittleTorrent is a native macOS BitTorrent client being built from scratch in **Swift + SwiftUI**. It exists because existing clients fail on two axes: Transmission (ugly UI; hangs 30+ s on quit) and qBittorrent (janky cross-platform Qt UI). The goal is a polished, first-class Mac app with a battle-tested torrent core, running as a **single self-contained in-process app** — no daemons, gone the instant you quit.

This file is a **checkpoint for resuming across sessions/days.** Read it together with `decisions.md`.

**Decision-tracking rule:** `decisions.md` is the authoritative record. Whenever **the user** makes a decision, append it there with a concise rationale. This plan summarizes state and next steps; `decisions.md` holds the durable log. Do not re-litigate decisions already recorded there.

## Hard constraints (shape all work)

- **No daemon / in-process only.** Single app; on quit everything must terminate immediately (no lingering process, no multi-second hang). We control shutdown.
- **Native, polished Mac UI.** No cross-platform-toolkit feel.
- **Core = libtorrent (2.x), compiled from source.** Vendored as source, statically linked with the Xcode toolchain. **No Homebrew / package manager / runtime dylibs.**
- **Own thin Objective-C++ bridge.** Do not adopt existing wrappers (unlicensed / unproven). Canopy's architecture is a reference only — its code is unlicensed, so do not copy it. The bridge is an implementation detail of the macOS engine — UI code never touches it directly (next constraint).
- **Engine abstraction.** The UI interacts only with one or more Swift `TorrentEngine` protocols — never with the bridge/libtorrent directly. The engine must be swappable (initial: libtorrent + platform crypto; future candidates: home-grown engine, or libtorrent + OpenSSL engine), and the architecture must carry to Windows with a different UI layer. Rationale in `decisions.md`.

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

### Step 1 (scaffolding) — ✅ COMPLETE 2026-12-24

All of pieces 1a–1k done (1g skipped — libtorrent compiled with **zero** source patches). Repo at `github`-less local `main`; every piece committed. Verified end to end:

- **Reproducible from a clean tree.** `rm -rf build` then the full pipeline: ~**42 s** total (libtorrent ~28 s / 180 translation units, xcodebuild ~14 s, fetch+generate stages 0 s cached). Only committed artifacts and pinned, checksum-verified downloads are used.
- **The Swift → Obj-C++ → libtorrent chain works.** The app prints libtorrent's real version `2.1.3.0` at runtime; `libtorrent::version()` is present in the linked image.
- **Both hard constraints hold.** `otool -L` shows nothing outside `@rpath/`, `/usr/lib/`, `/System/` — **no Homebrew, no third-party dylibs**, no Boost library (headers-only), libtorrent baked in as a static archive. The built-in crypto path is *enforced* (`-DCMAKE_DISABLE_FIND_PACKAGE_OpenSSL=ON`), not merely assumed.
- **Toolchain facts established:** AppleClang 21.0.0.21000401 compiles libtorrent 2.1.3 clean; CMake 4.5.2 and xcodegen 2.49.1 are pinned fetched deps (Xcode does not ship CMake); Boost 1.93.0 headers vendored at build time into gitignored `vendor/boost/`.
- **minOS pinned to 27.0 on both build sides** (user decision: *"Target MacOS 27 or above. This is just for me."*), verified via `vtool` — `minos 27.0, sdk 27.2`.
- Committed scripts: `fetch-cmake.sh`, `vendor-boost.sh`, `fetch-xcodegen.sh`, `generate-app-project.sh`, `build-engine.sh`. All idempotent and cwd-independent.

**Carry-forward gotchas for step 2** (full detail in `breakdown-2.md`'s carry-forward section): Debug builds split the executable, so `nm`/`otool` checks must target `LittleTorrent.debug.dylib`; xcodegen resolves `sources` against `--project-root`; bridge headers need **nullability annotations** or optionality leaks into the `TorrentEngine` surface; `$(SRCROOT)` resolves to `app/`.

### Step 2 (TorrentEngine protocol + libtorrent engine) — ✅ COMPLETE 2026-12-24

All 11 pieces (2a–2k) done; every piece committed. Verified end to end from a clean tree in **37 s** (180 fresh CXX compiles — freshness proven, not assumed), with all **8 selftest scenarios** exiting 0.

- **The architecture is decided and implemented** (2a): **Q1(a)** single app target + directory discipline; **Q2(b)** `TorrentEngine` (session) + `Torrent` (per-torrent) role split, events via `EngineEventHandler` closure type rather than a protocol; **Q3(b)** one serial `DispatchQueue(label: "engine.libtorrent.serial")` owning all libtorrent access, `async` public API, events delivered on `@MainActor`.
- **The protocol surface is FROZEN and held.** `app/Sources/Engine/` was frozen at 2b's commit `c66f74f` and verified **byte-identical through 2j** by `git diff` at every single piece — no protocol member was ever added, removed, or changed. This is the stable boundary step 3 builds against.
- **The three-layer split is enforced by audit, not by the compiler** (2a-Q1(a)): pure-Swift `Engine/`; `EngineLibtorrent/` as the only Swift touching the bridge; Obj-C++ confined to `Bridge/`. Every negative audit carries a **positive control**, because a grep that always matches is worse than no check.
- **Engine surface implemented:** add/remove (magnet + file), status snapshots, the alert loop with `@MainActor` event delivery, file priorities/selection + piece status, peers/trackers, speed limits/queueing/pause-resume, and fastresume + session-state persistence.
- **Selftest suite: 8 scenarios**, all **network-independent** by design. Non-vacuity proven by mutation in five pieces — **24 mutations total** (2f: 1, 2g: 3, 2h: 4, 2i: 7, 2j: 9), each with the failing layer attributed. This is the project's strongest verification practice and step 3 should inherit it.
- **Three specs contained false premises and were corrected rather than worked around:** 2h's "the fixture has an announce URL" (it has none), 2i's "pause → state is paused" (libtorrent's `pause()` never clears `auto_managed`, so an untouched torrent reads `.queued`), and the decomposition notes' "`test1.torrent` is single-file" (it is **multi-file** — 4 files, 104485 bytes, 7 pieces; still zero `announce` keys).
- **Both hard constraints still hold:** `otool -L` shows nothing outside `@rpath/`, `/usr/lib/`, `/System/`; OpenSSL suppression is *enforced* (`-DCMAKE_DISABLE_FIND_PACKAGE_OpenSSL=ON`) and re-confirmed.

**Carry-forward gotchas for step 3** (full detail in the "Executed … notes for later pieces" blocks under 2b–2k in `breakdown-2.md` — read them before decomposing):
- **A freshly added torrent reads `.queued`, not `.downloading`** — `torrent_flags::default_flags` includes `auto_managed | paused`, and the engine maps `queued = paused && autoManaged`. The UI must not assume a just-added torrent is immediately active.
- **`progress` is `total_wanted_done / total_wanted`**, *not* `torrent_status::progress` (which is "progress of the current task" and moves during checking).
- **`TorrentPeer` rates are libtorrent's PAYLOAD speeds**, not the protocol-inclusive `down_speed`/`up_speed`. Decide which the UI shows.
- **v2 torrent file paths arrive prefixed with the torrent name**; v1 paths do not. The UI must not assume one shape.
- **Reload restores session settings and DHT state but NOT torrents** — libtorrent keeps torrents out of `session_params` state, so re-adding is application-level work (matters for step 6).
- **Events are plain `@MainActor` closures, not `AsyncStream`** (recorded in `EngineEvent.swift`).

### Step 3 (Basic UI) — ✅ COMPLETE 2026-12-24

All 6 pieces (3a–3f) done; every piece committed. Verified end to end in the 2k mold: fresh build (`rm -rf build`, **43 s**, 180 fresh CXX compiles, zero network re-fetches — the pinned CMake/xcodegen live in `.cache/`), all **12 selftest scenarios** exit 0, `Engine/` freeze **byte-identical at `c66f74f`** through every piece, all boundary/debt audits clean with working positive controls, `project.yml` still no entitlements (non-sandboxed decision held).

- **The basic UI is built; its logic is verified headlessly.** A `@MainActor` `TorrentListViewModel` (constructor-injected `any TorrentEngine`) carries all presentation logic — rows, add (file/magnet), remove (with/without files), start/stop, polling — verified through `LT_SELFTEST` against the real `LibTorrentEngine` with temp dirs, network-independent. The SwiftUI views (`TorrentListView`) are thin over it. Step-3 mutation tally **25** (3b: 5, 3c: 12, 3d: 7, 3f: 1), each with the failing layer attributed.
- **`deleteFiles` semantics settled from vendored source** (3d): libtorrent's `delete_files` is **unconditional over the torrent's layout paths** (no "was it downloaded?" check), **async** via the disk thread, with parent-dir + part-file cleanup. The header prose ("files downloaded by this torrent") is looser than the code; built on the code.
- **🔴 Two carry-forward facts corrected by evidence** (3d, fixed at source in `breakdown-2.md`): v1 multi-file layout paths **DO** carry the torrent-name prefix (the 2g "v1 do not" claim was wrong, `torrent_info.cpp:1356`); `test1.torrent`'s files are **`a`/`b`/`c`/`d`**, not `bee`/`cee`/`dee` (a bencode misparse of `l1:be`+ends). Caught by the spec's own "do not assume" instruction.
- **🔴 The verification ceiling is real and recorded.** A green build + twelve-scenario sweep proves the **model/engine layer, NOT the GUI**. The GUI bootstrap (`AppEnvironment` init, `startSession`, `attach()`-after-start, view-model creation) is compile-verified only; list rendering, NSOpenPanel, the magnet sheet, the context-menu actions, the alert path, live polling, and the first-download TCC prompt are **all unverified until step 4 (AppleScript)**. Step 4 inherits this deferred list (3f's notes).

**Carry-forward gotchas for step 4** (full detail in `breakdown-3.md`'s 3e/3f notes):
- **Step 4 owns interactive UI verification** — the deferred list above; AppleScript drives the app to prove what 3e could only compile-verify.
- **The AppleScript TCC claim is now load-bearing** (Open questions below): sending Apple events generally requires the *sender* to hold Automation permission — a one-time prompt distinct from Screen Recording. **Confirm before relying on AppleScript as the testing vehicle**; it may trade one prompt for another rather than eliminating permissions.
- **`stop(id)` is `setAutoManage(false)` THEN `pause()`** (2i/3c) — step 4 must honor this ordering; a bare pause reads `.queued` and libtorrent's auto-manager un-pauses it.
- **A freshly added torrent reads `.queued`, not `.downloading`** (default_flags) — step 4's assertions must not assume a just-added torrent is active.
- **The app is non-sandboxed** (decision 2, held — `project.yml` has no entitlements). First GUI Downloads access triggers a one-time TCC prompt (expected, headlessly untestable).

## Next steps

**Per-step breakdown files (rule, 2026-12-24):** each step has its own `breakdown-N.md` holding its decomposition; `breakdown.md` is the **index** (status, execution protocol, pointer table). Decomposition remains **just-in-time**: a step is decomposed only after the previous step is fully executed and verified. Steps 3–7 below are requirements-only until then. (Old step 3 "Build the SwiftUI app" was split into steps 3 and 5, and new step 4 inserted, by user decision 2026-12-24 — see `decisions.md`.)

1. ~~**Scaffold the project**~~ — ✅ **DONE 2026-12-24**, see "Step 1 (scaffolding)" above; decomposition in `breakdown-1.md`. The anticipated Xcode-27 compiler-compatibility issues did not materialise: libtorrent 2.1.3 built clean with no patches.
2. ~~**Design + implement the `TorrentEngine` protocol layer + the libtorrent engine behind it**~~ — ✅ **DONE 2026-12-24**, see "Step 2" above; decomposition in `breakdown-2.md`. The protocol surface is frozen at `c66f74f` and was held byte-identical through every piece.
3. ~~**Basic UI**~~ *(first half of the old "Build the SwiftUI app" item; split by user decision 2026-12-24)*: a list of torrents; supporting adding torrent files and/or magnet links; each row shows the torrent name with download progress as a **text number** (not a progress bar); files download into the **user's Downloads folder**; start/stop/remove torrents **including removing their downloaded files**. → ✅ **DONE 2026-12-24**, see "Step 3 (Basic UI)" above; decomposition in `breakdown-3.md`.
4. **AppleScript support** *(new step, user 2026-12-24)*: AppleScript support for controlling the app's UI — at minimum listing torrents and performing common actions — so the app can be interactively tested **without needing full screen recording permission**. Placed before Advanced UI so it can also drive verification of that UI. → `breakdown-4.md` (**decomposed 2026-12-24** — 5 pieces 4a–4e, no DECISION pieces; see `breakdown-4.md`).
5. **Advanced UI** *(second half of the old item)*: **progress bars** for download progress; a **text-field filter** for text matching on torrent names; **status filters** (active/downloading/seeding/etc.); **preferences** for where to save torrents, including an **"ask each time"** option — plus anything else a modern macOS torrent client should have (user-delegated; candidates recorded in `breakdown-5.md`). Must first resolve the **App Sandbox fork** (non-sandboxed vs sandboxed + `NSOpenPanel` security-scoped bookmarks) and coordinate persisted-state flushing with step 6 — see `breakdown-5.md`.
6. **Guarantee fast, clean shutdown** *(was step 4)*: in-process teardown; app gone on quit. Must flush the state step 5 introduced (preferences, resume data) before exit — see `breakdown-6.md`.
7. **Test against real torrents** *(was step 5)* — including encrypted/PEX torrents and magnet links. (Note: with built-in crypto, `https://` tracker announces won't work — test torrents should use `http://` announces, magnets, and DHT.) → `breakdown-7.md` (fixtures live in this file, below).

   **Fixtures (user, 2026-12-24) — public torrents from linuxtracker.org:**
   - **Primary: `alpine-standard-3.24.1-x86_64.iso`** — info-hash `F6A86EEE64D65F3F970F22F64E584DFBF3A76D84`
     - torrent file: https://linuxtracker.org/torrents/f6a86eee64d65f3f970f22f64e584dfbf3a76d84/download/
     - magnet: `magnet:?xt=urn:btih:F6A86EEE64D65F3F970F22F64E584DFBF3A76D84&dn=alpine-standard-3.24.1-x86_64.iso`
   - **Secondary — only if extra confidence is needed: `debian-13.8.0-arm64-netinst.iso`** — info-hash `44F71FBAAB6C1D4293944613B83E93DA21E7A92E`
     - torrent file: https://linuxtracker.org/torrents/44f71fbaab6c1d4293944613b83e93da21e7a92e/download/
     - magnet: `magnet:?xt=urn:btih:44F71FBAAB6C1D4293944613B83E93DA21E7A92E&dn=debian-13.8.0-arm64-netinst.iso`

   **Caveat (user): these are real torrents.** Seed/peer availability is **not guaranteed** and download duration is **unknown**. A test that stalls or reports zero peers is not evidence of a bug — assertions must tolerate "no peers yet" and must not require completion within a fixed timeout. Start with alpine; escalate to debian only when more confidence is wanted.

   Also verify during this step whether linuxtracker's announce URLs are `http://` (compatible with built-in crypto) or `https://` (would not work — see the crypto limitation above).

**Queued maintenance task — ✅ DONE 2026-12-24 (commit `863c99b`; user directive, corrected same day):** immediately after piece **4a** finishes (committed + marked ✅), launch a subagent to split `app/Sources/SelfTest.swift` into sub-files organized by **tested functionality** — the file has grown to 12+ scenarios in a single file ("ridiculous in size", user). That subagent also adds a header comment directing future scenario additions into those functional sub-files rather than bloating the core — so **4b's `scriptingeA` and every addition after it lands in a sub-file, not the monolith**. The refactor is **behavior-preserving**: all scenarios must still pass (the regression sweep is the proof), `Engine/` stays frozen at `c66f74f`, boundary audits stay clean, and `generate-app-project.sh` is re-run. Then continue with the plan (piece **4b** onward). **Result:** split into `SelfTest.swift` (core, 327 lines — entry point, registry, shared helpers) + five functional sub-files: `SelfTestEngine` (session/addremove/status/alerts/limits/resume), `SelfTestStorage` (files/deletefiles), `SelfTestPeers` (peers), `SelfTestAppLayer` (appenv/viewmodel/uistate), `SelfTestScripting` (scripting). Scenarios moved verbatim into `extension SelfTest` blocks; the only code changes were access modifiers (`private` dropped from the scenarios and the shared helpers so sub-files can reference them). A directive comment sends future scenario additions to the sub-files. Verified in the trusted session: build clean, **all 13 scenarios exit 0**, `Engine/` freeze held at `c66f74f`, `#include`/`@import` audit empty. **4b's `scriptingeA` lands in `SelfTestScripting.swift`.**

**Queued maintenance task (user directive, 2026-12-24) — fires immediately after piece 4b:** add an **XCTest** unit-test suite for logic / anything testable that way, keeping the `LT_SELFTEST` harness for integration-style testing (real-libtorrent integration, the GUI bootstrap sequence, AE transport) — "both have their place" (user). If anything in SelfTest can move to XCTest, move it. Decision recorded in `decisions.md`. Subagent scope: (1) add a Unit Testing Bundle target to `app/project.yml` (extends 2a-Q1(a)'s single-target discipline — authorized here); (2) write XCTest unit tests for the dependency-free logic (e.g. `RowPresentation` formatters, `ScriptingTorrentRecord` mapping, descriptor/codec edge cases, other pure functions); (3) migrate cleanly-unit-testable checks out of the SelfTest scenarios, keeping integration checks in SelfTest — and **update step-4's scenario-count references** (`breakdown-4.md` 4c/4e say "fourteen scenarios") if whole scenarios move; (4) re-run `generate-app-project.sh`, prove the XCTest suite green, re-run the SelfTest regression sweep, hold the `Engine/` freeze at `c66f74f`, keep boundary audits clean. Then continue with the plan (piece **4c** onward).

## Open questions / blockers

- None blocking. Architecture direction is decided (`TorrentEngine` abstraction, see `decisions.md`); the protocol surface was designed in 2a/2b, **frozen at `c66f74f`, and held byte-identical through 2j** — step 3 builds against it as-is. Any new key step 3 needs comes back through the orchestrator as an approved protocol change, not a bridge-side ad-hoc.
- **Design forks recorded for step 5 (Advanced UI), to resolve before it is decomposed:** (a) the **App Sandbox posture** for arbitrary save locations — non-sandboxed, vs sandboxed with `NSOpenPanel` + security-scoped bookmarks; step 3's fixed Downloads-folder default is compatible with either, but "choose where to save" plus "ask each time" is not. (b) **Flushing preferences/resume state before the step-6 quit**, so step 5's new persisted state doesn't fight step 6's "gone the instant you quit". See `breakdown-5.md`.
- **Step 4 (AppleScript) TCC claim — investigated 2026-12-24; resolved pending 4d's empirical confirmation.** The claim is **real**: Automation TCC is sender-side, so the first `osascript` → LittleTorrent call fires a one-time "‹host› wants to control LittleTorrent" prompt (a distinct TCC category from Screen Recording and Accessibility). But it does **not** defeat the requirement — AE-driven verification captures **no pixels**, so Screen Recording is genuinely never needed; the cost is a one-time, single-click, revocable Automation grant scoped to one app, categorically lighter than Screen Recording. Caveats: ad-hoc rebuilds may re-prompt; a headless/SSH context cannot complete a grant (silent **-1743**). Piece **4d** establishes the machine-specific ground truth empirically (and reports NEEDS-USER-GRANT rather than a vacuous pass if blocked). **Permissions wall empirically cleared 2026-12-24:** `osascript -e 'tell application "LittleTorrent" to activate'` ran with no `-1743` denial (user-confirmed; the app launched), so the sender is authorized — though that was a *standard* event, custom commands still need 4b/4c, and ad-hoc rebuilds may re-prompt (D5). Full analysis in `breakdown-4.md`'s "The verification problem" section.
- ~~Minor: exact pinned Boost version + Xcode-27 clang compatibility of libtorrent 2.1.3 — verify during scaffolding.~~ **Both resolved 2026-12-24:** Boost **1.93.0** (checksum confirmed against Boost's own published metadata), and libtorrent 2.1.3 compiles clean under AppleClang 21.0.0.21000401 with **zero** patches.
- **Newly surfaced, not blocking:** with built-in crypto there are **no `https://` tracker announces**. Step 7 (real-torrent testing; was step 5 before the 2026-12-24 renumbering) must therefore confirm the linuxtracker fixtures announce over `http://`; if they are `https://`, revisit by vendoring BoringSSL as a compile-time switch (no app or bridge changes needed). See `decisions.md`.

## Key references

- Decisions: `decisions.md` (authoritative; records user-made decisions).
- Canopy — architecture/pitfalls reference only, **do not copy code** (unlicensed): https://github.com/Djozman/Canopy
- libtorrent build docs (dependencies, CMake/b2 options): `docs/building.rst` in the libtorrent repo (RC_2_1 branch).