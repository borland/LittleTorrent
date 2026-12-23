# LittleTorrent — Execution Breakdown

Decomposition of `plan.md`'s next steps into small, sequentially executable pieces. Each piece targets ~20 minutes of focused work — **a goal, not a cap** (user, 2026-12-24): the hard boundary is one subagent session / one context window, so the execution loop never crosses autocompact boundaries. Prefer natural, stop-safe chunks; estimates are guidance.

Status: step 1 decomposed and **in execution** — 1a ✅, 1b ✅, 1c ✅, 1d ✅, 1e ✅, 1f ✅, 1h ✅ (all 2026-12-24); **1g skipped (not needed)**; next up 1i, then 1j (step 1 complete after 1j). Decomposition is **just-in-time** (user decision, 2026-12-24): a step gets decomposed only after the previous step has been fully executed and verified. Steps 2–5: awaiting decomposition.

## Execution protocol (for the loop)

- **The orchestrator orchestrates — it does no detail work** (user, 2026-12-24). The orchestrator's only jobs are: decide the next step from `plan.md`/`decisions.md`, brief a subagent precisely, and ensure that step gets taken and recorded. **Anything requiring investigation, verification, diagnosis, building, testing, or authoring is delegated to a subagent** — *including running a piece's done-criteria checks*. The orchestrator acts on the subagent's report; it does not grep, read sources, or run commands itself to establish facts. The only work that stays with the orchestrator is bookkeeping: committing, marking pieces ✅, and keeping `plan.md`/`breakdown.md`/`decisions.md` current.
  - Rationale: the orchestrator's context window is the scarcest resource in the loop. Spending it on detail work causes autocompact before the plan finishes — exactly what the ~20-minute piece sizing exists to prevent. A delegated report costs a few hundred tokens; the same investigation done inline costs thousands and displaces later steps.
  - Corollary: when a subagent's report raises a question, the orchestrator either decides it from `decisions.md`/`plan.md`, or **delegates the investigation** — it does not investigate inline to "check quickly".
- Pieces are executed **one at a time, in ID order**, by fresh subagents. Steps run in order 1 → 5.
- **Just-in-time decomposition** (user, 2026-12-24): do NOT decompose step N+1 before step N is fully executed and verified — a step's pieces may depend on what its execution reveals.
- Before executing a piece: its stated dependencies must be complete.
- After a piece: the orchestrator **has a subagent verify the done criteria** (that subagent runs the listed checks and reports their verbatim output), then the orchestrator **commits** the result and marks the piece ✅ below.
- **Stop/abort is safe between any two pieces** — the repo is always left in a consistent, committed state. To resume, read this file and the status markers.
- Pieces marked **DECISION** require the user/orchestrator to pick an option before execution; executors must not decide unilaterally.
- Done-criteria commands assume repo root `/Users/orion/PersonalDev/LittleTorrent`.

## Step 1 — Scaffolding

Decomposed 2026-12-24 (subagent draft; orchestrator-integrated). Orchestrator-verified corrections:
- **Xcode 27.2 does NOT ship CMake** (checked Xcode.app/Developer/usr/bin, Toolchains, PATH). CMake becomes a pinned dependency: v4.5.2 (verified = latest release; download URL returns 200), fetched by a committed script into gitignored `.cache/`. libtorrent floor: CMake ≥ 3.20 (CMakeLists.txt:1).
- Boost pinned at **1.93.0** (tarball URL verified 200). The sha256 quoted in 1d is **not independently verified** — scripts verify at fetch time and fail loudly; on mismatch, re-source the official checksum and update the script before proceeding.
- ~~No OpenSSL in the macOS SDK → CMake takes the built-in crypto path (CommonCrypto SHA-1), matching decisions.md.~~ **Corrected 2026-12-24 (piece 1e):** true of the *SDK* but false of the *machine* — Homebrew's OpenSSL 3.6.3 at `/opt/homebrew/lib/libcrypto.dylib` is discoverable by CMake's default search with no env var set, which would have linked a Homebrew dylib and overridden the built-in-crypto decision. Configure must pass `-DCMAKE_DISABLE_FIND_PACKAGE_OpenSSL=ON`. See `decisions.md`.
- `vendor/libtorrent` is a depth-1 clone at `f842b09` (~21 MB incl. `.git`). CMake target `torrent-rasterbar`, no OUTPUT_NAME → static artifact `libtorrent-rasterbar.a`. `BUILD_SHARED_LIBS` defaults ON → must pass OFF. `webtorrent=OFF` matters (deps/libdatachannel is an empty submodule; CMakeLists.txt gates static+webtorrent on it).
- Smoke symbol: `libtorrent::version()` (include/libtorrent/version.hpp) — trivially callable from an Obj-C++ shim.

Order: 1a ✅ → 1b ✅ → 1c ✅ → 1d ✅ → 1e ✅ → 1f ✅ → ~~1g~~ **(skipped — 1f succeeded)** → 1h ✅ → 1i → 1j. 1h was independent of 1c–1g and ran after 1f.

### 1a · Build-integration choices · **DECISION** · Deps: none · Est(goal): 10m · ✅ RESOLVED 2026-12-24 — answers recorded in decisions.md (committed with 1b)
- **Q1 — libtorrent vendoring style → RESOLVED (user): (b) Git submodule** pinned at `f842b09`. Accepted consequence: local compile fixes live as local commits inside the submodule (detached-HEAD workflow); the root repo records the submodule's SHA; upstream reference stays clean and re-syncable.
- **Q2 — CMake sourcing → RESOLVED (orchestrator): pinned official tarball** (v4.5.2 universal) fetched by committed `scripts/fetch-cmake.sh` into gitignored `.cache/`, sha256-verified at fetch time — reproducible from committed artifacts, no install, honors no-Homebrew. (Manual CMake.app install rejected: breaks reproducibility; Homebrew excluded by constraint.)
- **Q3 — App-project mechanism → RESOLVED (user): xcodegen.** Committed `app/project.yml` = source of truth; pinned xcodegen binary fetched into `.cache/` (same checksum pattern as 1c); generated `app/LittleTorrent.xcodeproj` is gitignored and regenerated by a committed script before builds. Fallback if generation misbehaves: user creates the project once in Xcode GUI.

### 1b · git init, .gitignore, initial commit · EXEC · Deps: 1a ✅ · Est(goal): 10m · ✅ 2026-12-24 (commit `c9e07fa`, branch `main`)
`git init` at repo root; verify identity (`git var GIT_AUTHOR_IDENT`; if unset, set repo-local user.name/email). Write .gitignore: `build/`, `.cache/`, `DerivedData/`, `xcuserdata/`, `*.xcuserstate`, `.DS_Store`. Apply 1a-Q1 = **submodule**: `git submodule add https://github.com/arvidn/libtorrent.git vendor/libtorrent` — registers the existing clone (already at f842b09); verify `git submodule status` shows `f842b09` and `.gitmodules` records `branch = RC_2_1` (set it if missing). If adding the existing shallow clone misbehaves: remove the directory, `git submodule add --depth 1 -b RC_2_1 <url> vendor/libtorrent`, then pin exactly via `git -C vendor/libtorrent fetch --depth 1 origin f842b09db3a9720120d9bb7f3c053cdc3bf31939 && git -C vendor/libtorrent checkout f842b09` (GitHub allows fetching by SHA). Initial commit: plan.md, decisions.md, breakdown.md, `.gitmodules` + gitlink (the submodule holds the vendor tree, not the root repo).
**Done:** `git log --oneline | wc -l` = 1; `git status --porcelain` empty; `git check-ignore -q build` and `-q .cache` exit 0; `.gitmodules` exists and `git submodule status` shows f842b09 with no `+`/`-` prefix.

**Executed 2026-12-24 — notes for future verification runs:**
- In-place submodule registration worked; no remove-and-re-clone fallback needed. `git submodule add` did not record the branch, so `branch = RC_2_1` was added via `git config -f .gitmodules`.
- **Gotcha:** `git check-ignore -q build` exits 1 when `build` does not exist — git cannot tell a nonexistent path is a directory, so a trailing-slash pattern (`build/`) never matches it. Empty `build/` and `.cache/` directories were created to make the check pass; both are gitignored and untracked, and 1c/1e populate them anyway. If those dirs are ever removed, re-run the check as `git check-ignore -q build/` (or expect exit 1).

### 1c · Pinned CMake fetch script · EXEC · Deps: 1b ✅ · Est(goal): 10m · ✅ 2026-12-24
Write `scripts/fetch-cmake.sh` (bash, `set -euo pipefail`, idempotent — skip if already extracted): download `https://github.com/Kitware/CMake/releases/download/v4.5.2/cmake-4.5.2-macos-universal.tar.gz` into `.cache/downloads/`, verify sha256 `55d0cc30ab949dfa074a84cce5b90b45554ed035e032cd6470bc8dae09e86778`, extract into `.cache/cmake/4.5.2/`. Run it; commit the script (`.cache/` is gitignored). On checksum mismatch: stop, fetch the official checksum, update the script, re-run.
**Done:** `CM=$(find .cache/cmake -type f -name cmake -perm -u+x | head -1); "$CM" --version` prints 4.5.2; `scripts/fetch-cmake.sh` exists and is committed.

**Executed 2026-12-24 — notes for later pieces:**
- Pinned checksum **matched on first fetch**; no mismatch handling needed. Tarball 92,800,526 bytes (~88.5 MiB); `.cache/` now 373 MB (gitignored).
- **1e/1j should resolve the cmake binary via the script, not `find`:** `CM=$(./scripts/fetch-cmake.sh)` — the script prints the absolute path as its only stdout line and is idempotent. Layout is `cmake-4.5.2-macos-universal/CMake.app/Contents/bin/cmake`.
- Both code paths exercised and verified: cached (prints path, no-ops) and fresh extract from the cached tarball (skip download → verify → extract).
- Orchestrator hardening applied before commit: `find … | head -1` → `find … -print -quit`, removing a `pipefail`+SIGPIPE abort hazard if `find` ever matched more than one binary.
- This machine has `/sbin/sha256sum`; the script prefers it and falls back to `shasum -a 256`.

### 1d · Vendor Boost 1.93.0 headers · EXEC · Deps: 1b ✅ · Est(goal): 20m · ✅ 2026-12-24
**Mechanism changed 2026-12-24 (user): fetch at build time, do NOT commit the extracted tree** — see `decisions.md`. Consistent with 1a-Q2 (CMake).
Write `scripts/vendor-boost.sh` (bash, `set -euo pipefail`, idempotent — skip download if the tarball is already in `.cache/downloads/`, skip extraction if `vendor/boost/boost/version.hpp` already exists): download `https://archives.boost.io/release/1.93.0/source/boost_1_93_0.tar.bz2` (234,106,379 bytes) into `.cache/downloads/`, verify sha256 `f398a9271c363c7a6bb51f57734db9226dd8a89be2bad6792ba906c9e5b0febb`, then extract only the header subtree: `tar -xjf <tarball> -C vendor/boost --strip-components=1 boost_1_93_0/boost` → `--strip-components=1` drops `boost_1_93_0/`, so headers land at `vendor/boost/boost/...` and the include dir is `<root>/vendor/boost` (so `#include <boost/asio.hpp>` resolves). Add `vendor/boost/` to `.gitignore` and commit the script **+ the .gitignore change only**. Record `du -sh vendor/boost` in the commit message as information (it is not committed).
Checksum provenance for the script's comment: the value is confirmed against Boost's published metadata at `https://archives.boost.io/release/1.93.0/source/boost_1_93_0.tar.bz2.json` (verified 2026-12-24; there is no `.sha256` sidecar). On checksum mismatch: stop, re-fetch that `.json`, update the script, re-run.
**Done:** `vendor/boost/boost/version.hpp` exists; `grep 'define BOOST_VERSION ' vendor/boost/boost/version.hpp` shows `109300`; spot-check `vendor/boost/boost/{asio.hpp,beast.hpp,crc.hpp,json,multiprecision,date_time}` exist; `scripts/vendor-boost.sh` is committed; `git check-ignore -q vendor/boost` exits 0; `git status --porcelain` empty after the orchestrator's commit (i.e. nothing under `vendor/boost` is tracked).

**Executed 2026-12-24 — notes for later pieces:**
- **Criterion corrected:** Boost 1.93.0 ships CRC as a single header `boost/crc.hpp` — there is **no** `boost/crc/` directory (confirmed against the tarball: `tar -tf … 'boost_1_93_0/boost/crc*'` → `boost_1_93_0/boost/crc.hpp`). The original criterion asked for a `crc` directory, which does not exist. libtorrent includes `<boost/crc.hpp>`, so `crc.hpp` is the right check.
- Checksum matched; tarball exactly 234,106,379 bytes. Extracted tree: **189 MB, 16,623 files**, gitignored (not committed).
- Include dir confirmed: `<repo>/vendor/boost`, so `#include <boost/asio.hpp>` resolves.
- **Boost components libtorrent actually includes** (cross-checked against `vendor/libtorrent/{include,src}` — all present in the extracted tree): dirs `asio, beast, container, date_time, functional, intrusive, json, logic, multi_index, multiprecision, pool, predef, range, system`; single headers `asio.hpp, config.hpp, crc.hpp, json.hpp, multi_index_container.hpp, shared_array.hpp, version.hpp`.
- **Orchestrator change before commit:** removed the script's `.gitignore`-appending block. A dependency-fetch script should not mutate tracked files — it would create unexpected diffs when 1j re-runs the pipeline from clean. `vendor/boost/` is committed in `.gitignore` instead. (The original append also had to repair a missing trailing newline in `.gitignore`; that repair is kept.)
- The `.gitignore` previously had **no trailing newline** — fixed as part of this piece.

### 1e · Configure libtorrent static build · EXEC · Deps: 1c, 1d · Est(goal): 10m · ✅ 2026-12-24
**Prerequisite (added 2026-12-24):** `git -C vendor/libtorrent submodule update --init deps/try_signal` — required unconditionally by the build; see `decisions.md`.
From repo root ($CM = cmake binary from 1c): `env -u BOOST_ROOT "$CM" -S vendor/libtorrent -B build/libtorrent -G "Unix Makefiles" -DCMAKE_BUILD_TYPE=Release -DCMAKE_OSX_ARCHITECTURES=arm64 -DBUILD_SHARED_LIBS=OFF -Dencryption=ON -Ddht=ON -Dwebtorrent=OFF -Dbuild_tests=OFF -Dbuild_examples=OFF -Dbuild_tools=OFF -Dpython-bindings=OFF -DBoost_INCLUDE_DIR=$PWD/vendor/boost -DBoost_NO_SYSTEM_PATHS=ON -DCMAKE_DISABLE_FIND_PACKAGE_OpenSSL=ON` (`env -u BOOST_ROOT` follows building.rst's warning about BOOST_ROOT env contamination; the last flag enforces the built-in crypto path — see `decisions.md`).
**Done:** `build/libtorrent/CMakeCache.txt` exists; grep shows `BUILD_SHARED_LIBS:BOOL=OFF`, Boost_INCLUDE_DIR → vendor/boost, encryption/dht ON, webtorrent/build_tests OFF; configure log reports Boost 1.93.0; `grep TORRENT_USE_LIBCRYPTO build/libtorrent/CMakeFiles/torrent-rasterbar.dir/flags.make` returns nothing (built-in crypto).

**Executed 2026-12-24 — notes for later pieces:**
- First attempt FAILED at Generate with two independent causes, both now fixed and recorded in `decisions.md`: uninitialized nested submodules (`deps/try_signal`) and Homebrew OpenSSL hijacking the crypto backend. The corrected run above succeeded; **exit 0**, `Configuring done (2.4s)`.
- Resolve cmake via the script, not `find`: `CM=$(./scripts/fetch-cmake.sh)` → CMake 4.5.2. Compiler picked up: **AppleClang 21.0.0.21000401** (`/usr/bin/c++`).
- `-DCMAKE_DISABLE_FIND_PACKAGE_OpenSSL=ON` works as intended: no OpenSSL discovery in the log, and `flags.make` carries none of `TORRENT_USE_LIBCRYPTO` / `TORRENT_USE_OPENSSL` / `TORRENT_USE_LIBGCRYPT`. The only `TORRENT_USE_*` define is `TORRENT_USE_RTC=0` (webtorrent-off marker). So `config.hpp:109-113` will select `TORRENT_USE_COMMONCRYPTO` — the built-in path, as decided.
- Full `CXX_DEFINES`: `-DBOOST_ASIO_HAS_STD_CHRONO -DBOOST_ASIO_NO_DEPRECATED -DBOOST_EXCEPTION_DISABLE -DBOOST_SYSTEM_USE_UTF8 -DTORRENT_ABI_VERSION=2 -DTORRENT_BUILDING_LIBRARY -DTORRENT_USE_RTC=0 -D_FILE_OFFSET_BITS=64`.
- Only `deps/try_signal` was initialized; `deps/asio-gnutls`, `deps/libdatachannel`, `simulation/libsimulator` remain uninitialized by design (all gated off or unreferenced). `try_signal.cpp` is wired into the target — confirmed by a `try_signal.cpp.o` rule in `build/libtorrent/CMakeFiles/torrent-rasterbar.dir/build.make`.
- Benign: CMake developer warnings about policy CMP0183 from libtorrent's own `cmake/Modules/LibtorrentMacros.cmake:10` (CMake 4.x vs libtorrent 2.1 quirk). Does not affect the build.
- **1f inherits this exact configure**; `build/libtorrent/` is already generated, so 1f can build directly without reconfiguring.

### 1f · Build libtorrent static library · EXEC · Deps: 1e · Est(goal): 20m (wall time 5-20 min, mostly waiting) · ✅ 2026-12-24
Run `cmake --build build/libtorrent --parallel $(sysctl -n hw.ncpu)`. Do NOT patch sources in this piece — on failure, capture the first error cluster (first ~50 errors, grouped by cause) and report to orchestrator; orchestrator inserts 1g. `build/` is gitignored, so a failed build leaves nothing to commit.
**Done:** exit 0; `find build/libtorrent -name '*.a'` lists `libtorrent-rasterbar.a`; `nm <that .a> | c++filt | grep -m1 'libtorrent::version'` non-empty.

**Executed 2026-12-24 — notes for later pieces:**
- **Exit 0. 1g is NOT needed** — Xcode 27.2's AppleClang 21.0.0.21000401 compiles libtorrent 2.1.3 with **no source patches**. This was step 1's biggest unknown and it resolved clean.
- Done criteria, verbatim: `find build/libtorrent -name '*.a'` → exactly one result, `/Users/orion/PersonalDev/LittleTorrent/build/libtorrent/libtorrent-rasterbar.a`; `nm … | c++filt | grep -m1 'libtorrent::version'` → `0000000000000000 T libtorrent::version()`; `file …` → `current ar archive` (static, not a dylib).
- Full log: `/tmp/lt-1f-build.log`, tail `[100%] Linking CXX static library libtorrent-rasterbar.a` / `[100%] Built target torrent-rasterbar`.
- ⚠️ **Unresolved anomaly — 1j must settle this.** The executor reported the build taking **27 seconds** and attributed it to being "likely incremental — most objects already built". That attribution is the executor's *speculation*, not a measured fact, and it is suspect: 1e was configure-only and explicitly ran no build, so there were no prior objects to reuse, and a full libtorrent compile (~200 translation units) does not finish in 27 s. Either the executor measured a redundant re-invocation after a background build had already finished, or the reported duration is simply wrong. **The artifact evidence is independent of the timing and is what 1f's criteria actually require**, so the piece stands — but "how long does a full build take" is unproven, and a partial archive would not be distinguishable from a complete one by the criteria above.
  - **Consequence for 1j:** the clean rebuild (`rm -rf build` + full pipeline) is now load-bearing, not a formality. It is the only thing that proves a from-scratch build actually completes. Do not let 1j pass on a cached or partially-built tree.
  - **Consequence for 1i:** linking the app against the `.a` is the real completeness check — a missing translation unit surfaces as an unresolved symbol at link time, not silently.
- Executor protocol note: the subagent spawned a stray 5-minute background `sleep` while waiting on the build, against its brief ("do not use long foreground sleeps"). Harmless and self-terminating, but future build pieces should wait on the task notification directly.

### 1g · Fix Xcode-27 clang error clusters · ~~EXEC (CONDITIONAL)~~ · **SKIPPED 2026-12-24 — 1f built clean, no source patches were needed. Do not run.** · Deps: 1f failure report · Est(goal): 20-30m · ⊘
Apply minimal, mechanical patches to vendor/libtorrent sources for the reported errors (usual suspects with very new clang/libc++: missing `<cstdint>` includes, stricter template diagnostics, deprecated APIs). Rebuild with 1f's command until exit 0. If the remaining error surface exceeds one session, stop and report so the orchestrator splits further. Commit message notes vendor/libtorrent now diverges from upstream f842b09 (or keep patches in a root-repo `patches/` dir if 1a-Q1 = submodule).
**Done:** all 1f done-criteria pass; `git status --porcelain` shows only intended vendor changes (or patch files).

### 1h · App target skeleton via xcodegen (SwiftUI) · EXEC · Deps: 1b ✅ · Est(goal): 25m · ✅ 2026-12-24
Per 1a-Q3 = xcodegen: (1) `scripts/fetch-xcodegen.sh` — pin the latest stable yonaskolb/XcodeGen release (**2.49.1**, asset `xcodegen.zip`; verify tag + asset name at pin time), download into `.cache/downloads/`, sha256-verify, extract the binary into `.cache/xcodegen/`. **Checksum approach is RESOLVED — see `decisions.md`: trust-on-first-use pinning.** xcodegen publishes no checksum, so pin the *observed* sha256 + byte size into the script and fail loudly on any later mismatch; the first download is necessarily unverified. Do not investigate alternatives — this is decided. (2) `scripts/generate-app-project.sh` — run fetch (idempotent) then `xcodegen generate` from `app/`. (3) Commit `app/project.yml`: macOS application target `LittleTorrent`, deployment target matching the libtorrent build (check `CMAKE_OSX_DEPLOYMENT_TARGET` in `build/libtorrent/CMakeCache.txt`; if unset, host default — verify the linker accepts), sources = `app/Sources`, ad-hoc signing (`CODE_SIGN_IDENTITY="-"`), shared scheme `LittleTorrent`. (4) `app/Sources/LittleTorrentApp.swift` (@main SwiftUI App, empty WindowGroup). Add generated `app/LittleTorrent.xcodeproj/` to .gitignore. Build: `scripts/generate-app-project.sh` then `xcodebuild -project app/LittleTorrent.xcodeproj -scheme LittleTorrent -destination 'platform=macOS,arch=arm64' -derivedDataPath build/DerivedData build`.
**Done:** BUILD SUCCEEDED; `build/DerivedData/Build/Products/Debug/LittleTorrent.app` exists; `app/project.yml` + both scripts committed; `git check-ignore -q app/LittleTorrent.xcodeproj` exits 0.

**Executed 2026-12-24 — notes for later pieces:**
- `** BUILD SUCCEEDED **`, exit 0. Ad-hoc signed arm64 bundle (`codesign -dv`: `Signature=adhoc`, `Identifier=com.littorrent.LittleTorrent`); executable is `Mach-O 64-bit executable arm64`.
- xcodegen **2.49.1** pinned, trust-on-first-use: sha256 `85a9fc411a8d0c1679093b9cd56f6cc4d6b360758eb8a0819cc730e10730f63b`, size `5801222`. Tag and asset name were verified against the GitHub releases API before pinning. **The binary nests one level deeper than the install dir:** `.cache/xcodegen/xcodegen/bin/xcodegen` — always resolve via `XC=$(./scripts/fetch-xcodegen.sh)`, never hardcode.
- **`CMAKE_OSX_DEPLOYMENT_TARGET` is present but EMPTY** in `build/libtorrent/CMakeCache.txt` (line 201). Per the brief nothing was invented: `app/project.yml` sets no `deploymentTarget`, so both the lib and the app take the host/SDK default and therefore agree. **1i:** if the linker complains about a minOS/arch mismatch, this is the knob — set it in *both* places, not just one.
- **Gotcha for future `project.yml` edits:** xcodegen resolves `sources` paths against `--project-root`, **not** against the spec file's own directory. `path: Sources` fails with `Spec validation error: Target "LittleTorrent" has a missing source directory ".../Sources"`. The correct form is `app/Sources` with `--project-root "$ROOT"` passed by `scripts/generate-app-project.sh`. The spec documents this at the top.
- **The shared scheme is NOT committed, deliberately.** XcodeGen writes it to `app/LittleTorrent.xcodeproj/xcshareddata/xcschemes/LittleTorrent.xcscheme`, which is inside the gitignored `app/LittleTorrent.xcodeproj/`. This is consistent with 1a-Q3 (generated project is gitignored and regenerated by a committed script) — the scheme is generated output fully determined by the committed `project.yml`, so committing it would be redundant and would drift. "Shared" means `xcshareddata`, not `xcuserdata`; that is satisfied. **Do not add a gitignore negation** — negation cannot re-include files under an excluded parent directory, so it would require restructuring the parent rule for no benefit.
- `GENERATE_INFOPLIST_FILE: "YES"` is set (orchestrator-approved): without an `info:` section xcodegen would otherwise write plists at generation time. Synthesis confirmed working (bundle has `Info.plist entries=17`). Keeps the tracked file list at four files.
- `scripts/generate-app-project.sh` is cwd-independent (verified by running it from `/tmp`).
- **No libtorrent wiring in this piece** — no include paths, library search paths, or link flags. That is 1i.

### 1i · Wire library + Swift→C++ smoke test · EXEC · Deps: 1f or 1g; 1h · Est(goal): 25m · ⬜
Add `app/Sources/Bridge/SmokeBridge.h/.mm`: Obj-C class with `+ (NSString *)libtorrentVersion` implemented as `[NSString stringWithUTF8String:libtorrent::version()]` (`#include <libtorrent/version.hpp>`); call it from the App's init with `fputs` + `fflush` (headless-checkable). Build settings live in `app/project.yml` (xcodegen source of truth — edit the yml, then re-run `scripts/generate-app-project.sh`): `HEADER_SEARCH_PATHS = $(SRCROOT)/../vendor/libtorrent/include $(SRCROOT)/../vendor/boost`; `LIBRARY_SEARCH_PATHS = $(SRCROOT)/../build/libtorrent`; `OTHER_LDFLAGS += -ltorrent-rasterbar`. Rebuild and run the app binary.
**Done:** xcodebuild succeeds; `nm build/DerivedData/Build/Products/Debug/LittleTorrent.app/Contents/MacOS/LittleTorrent | c++filt | grep -m1 'libtorrent::version'` non-empty (proves Swift → Obj-C++ → libtorrent static link); running the binary prints "2.1.3" within 5 s (then kill it); `otool -L` on the binary lists only /usr/lib and /System paths (no third-party dylibs).

### 1j · Clean end-to-end rebuild verification · EXEC · Deps: 1i · Est(goal): 20m · ⬜
Write `scripts/build-engine.sh` wrapping 1e's configure + 1f's build commands verbatim (committed). Then `rm -rf build` and re-run the entire pipeline from clean: fetch-cmake.sh, vendor-boost.sh (both idempotent), build-engine.sh, xcodebuild, 1i's smoke checks — proving a reproducible from-source build using only committed artifacts and pinned downloads.
**Done:** full pipeline green from a clean `build/`; `scripts/build-engine.sh` exists and is committed; `git status --porcelain` empty after orchestrator commit.

**Executor risks (from decomposition agent):** ~~Xcode-27 clang vs libtorrent 2.1.3 is the biggest unknown (1g absorbs the first fix cluster; may need repeats).~~ **Resolved 2026-12-24: libtorrent 2.1.3 compiles clean under AppleClang 21.0.0.21000401 with zero patches — 1g skipped.** CMake 4.5.2 FindBoost with a vendored header tree: ~~the `Boost_INCLUDE_DIR` override should work; fallbacks are `-DBOOST_ROOT` or pinning CMake 3.31.x (still ≥ 3.20).~~ **Resolved 2026-12-24: the `Boost_INCLUDE_DIR` override worked (Boost 1.93.0 found, no fallback needed).** ~~Committing the Boost tree adds ~100-250 MB to the repo~~ ** moot — resolved 2026-12-24: Boost is fetched at build time into gitignored `vendor/boost/`, not committed (see `decisions.md`)**. Possible minOS/arch mismatch between the CMake-built .a and the app target — add `-DCMAKE_OSX_DEPLOYMENT_TARGET` if the linker complains. 1h uses xcodegen (1a-Q3 resolved): the release publishes no checksum, so verification is **trust-on-first-use pinning — resolved 2026-12-24, see `decisions.md`**; xcodegen is a build-time generator whose output is gitignored and never linked, so the weakened verification carries no runtime risk. If xcodegen generation misbehaves, fallback = user creates the project once in Xcode GUI.

**Cross-step assumptions:** Step 2's bridge reuses 1i's include/link wiring (the smoke shim is a placeholder carrying no architectural weight); layout conventions (`vendor/`, `app/`, `scripts/`, gitignored `build/` + `.cache/`) persist into steps 2-5; no TorrentEngine surface is assumed — protocol design starts fresh in step 2.

## Step 2 — TorrentEngine protocol layer + libtorrent engine

_Pending decomposition._

## Step 3 — SwiftUI app

_Pending decomposition._

## Step 4 — Fast, clean shutdown

_Pending decomposition._

## Step 5 — Real-torrent testing

_Pending decomposition._