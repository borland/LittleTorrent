# LittleTorrent — Execution Breakdown

Decomposition of `plan.md`'s next steps into small, sequentially executable pieces. Each piece targets ~20 minutes of focused work — **a goal, not a cap** (user, 2026-12-24): the hard boundary is one subagent session / one context window, so the execution loop never crosses autocompact boundaries. Prefer natural, stop-safe chunks; estimates are guidance.

Status: **STEP 1 COMPLETE** (2026-12-24) — 1a ✅, 1b ✅, 1c ✅, 1d ✅, 1e ✅, 1f ✅, 1h ✅, 1i ✅, 1j ✅, 1k ✅; **1g skipped (not needed — libtorrent compiled with zero patches)**. The scaffolding builds and verifies end to end from a clean tree in ~42 s.

**STEP 2 COMPLETE 2026-12-24** — all 11 pieces **2a–2k ✅**. Verified end to end from a clean tree in **37 s** (180 fresh CXX compiles prove it wasn't cached), with all **8 selftest scenarios** exiting 0, the corrected 1j constraint checks passing, OpenSSL suppression confirmed still in force, and every boundary/debt audit empty with a working positive control. `git status` clean; 2k changed nothing.

**STEP 3 COMPLETE 2026-12-24** — all 6 pieces **3a–3f ✅**. Verified end to end in the 2k mold: fresh build (`rm -rf build`, **43 s**, 180 fresh CXX compiles, zero network re-fetches — the pinned CMake/xcodegen live in `.cache/`), all **12 selftest scenarios** exit 0, the `Engine/` freeze **byte-identical at `c66f74f`** through every piece, all boundary/debt audits clean with working positive controls, and `project.yml` still carries no entitlements (the non-sandboxed decision held). Step-3 mutation tally **25** (3b: 5, 3c: 12, 3d: 7, 3f: 1). **The basic UI is built and its logic verified headlessly; the GUI's interactive behavior is unverified until step 4** — a green sweep proves the model/engine layer, not that a list renders (NSOpenPanel, the magnet sheet, the context menu, and the GUI bootstrap are all deferred to step 4's AppleScript). Two carry-forward facts were corrected by evidence during 3d (v1 multi-file paths **DO** carry the torrent-name prefix; `test1.torrent`'s files are `a`/`b`/`c`/`d`, not `bee`/`cee`/`dee` — a bencode misparse).

Per-piece highlights: **2a** the only DECISION (Q1(a) single app target, Q2(b) `TorrentEngine`+`Torrent` split, Q3(b) serial queue + async/await); **2b** the pure-Swift protocol, **frozen at `c66f74f` and byte-identical through 2j** — verified by `git diff` at every piece; **2c–2d** the three-layer split and the bridge; **2e–2j** the engine surface; **2k** the clean-pipeline re-verification.

Non-vacuity was proven by mutation in five pieces — **24 mutations total** (2f: 1, 2g: 3, 2h: 4, 2i: 7, 2j: 9), each with the failing layer attributed. Three specs turned out to contain false premises and were corrected rather than worked around: 2h's "fixture has an announce URL", 2i's "pause → state is paused" (libtorrent's `pause()` never clears `auto_managed`), and the decomposition notes' "`test1.torrent` is single-file" (it is **multi-file** — 4 files, 104485 bytes, 7 pieces; still **zero `announce` keys**, so network independence is unaffected).

**Known gaps, recorded not hidden:** `save_resume_data_failed_alert` is code-inspected but not runtime-exercised; `TorrentPeer` field mapping is compile-verified but never executed (no network-independent way to produce a peer); `SessionSettings`' queuing limits are compile-verified only. **Steps 6 and 7 are where these could get genuine coverage.** Decomposition is **just-in-time** (user decision, 2026-12-24): a step gets decomposed only after the previous step has been fully executed and verified. Step 3 was completed 2026-12-24 (`breakdown-3.md`); step 4 was decomposed 2026-12-24 (`breakdown-4.md`); steps 5–7 await decomposition (requirements recorded 2026-12-24; see the pointer table below).

## Execution protocol (for the loop)

- **The orchestrator orchestrates — it does no detail work** (user, 2026-12-24). The orchestrator's only jobs are: decide the next step from `plan.md`/`decisions.md`, brief a subagent precisely, and ensure that step gets taken and recorded. **Anything requiring investigation, verification, diagnosis, building, testing, or authoring is delegated to a subagent** — *including running a piece's done-criteria checks*. The orchestrator acts on the subagent's report; it does not grep, read sources, or run commands itself to establish facts. The only work that stays with the orchestrator is bookkeeping: committing, marking pieces ✅, and keeping `plan.md`/`breakdown*.md`/`decisions.md` current.
  - Rationale: the orchestrator's context window is the scarcest resource in the loop. Spending it on detail work causes autocompact before the plan finishes — exactly what the ~20-minute piece sizing exists to prevent. A delegated report costs a few hundred tokens; the same investigation done inline costs thousands and displaces later steps.
  - Corollary: when a subagent's report raises a question, the orchestrator either decides it from `decisions.md`/`plan.md`, or **delegates the investigation** — it does not investigate inline to "check quickly".
- Pieces are executed **one at a time, in ID order**, by fresh subagents. Steps run in order 1 → 7.
- **Just-in-time decomposition** (user, 2026-12-24): do NOT decompose step N+1 before step N is fully executed and verified — a step's pieces may depend on what its execution reveals.
- Before executing a piece: its stated dependencies must be complete.
- After a piece: the orchestrator **has a subagent verify the done criteria** (that subagent runs the listed checks and reports their verbatim output), then the orchestrator **commits** the result and marks the piece ✅ in that step's `breakdown-N.md`.
- **Stop/abort is safe between any two pieces** — the repo is always left in a consistent, committed state. To resume, read this file and the status markers.
- Pieces marked **DECISION** require the user/orchestrator to pick an option before execution; executors must not decide unilaterally.
- Done-criteria commands assume repo root `/Users/orion/PersonalDev/LittleTorrent`.

## Step files (pointer table)

**Since 2026-12-24 each step lives in its own file.** This document is the index — title, status, and the global execution protocol; the piece bodies, Done criteria, and execution notes for each step live in that step's `breakdown-N.md`, moved verbatim from the original single-file breakdown.

> **⚠️ For any reader or executor working on step 2:** the step-2 piece specs — including `### 2j` and the "Executed 2026-12-24 — notes for later pieces" blocks under 2b–2i — now live in **`breakdown-2.md`**. They are no longer in this file. **Read the notes blocks before executing: they carry ABI-2 traps, async-write traps, and the audit patterns that actually work.** 2k in particular must adopt the corrected boundary-audit pattern recorded under 2h — the bare words `trackers`/`peers` are protocol vocabulary and will always match, so they are unusable in a negative check — and must also know that `SessionSettings`' queuing limits are **compile-verified only**, not runtime-verified (2i).

| Step | Title | File | Status |
|---|---|---|---|
| 1 | Scaffolding | `breakdown-1.md` | ✅ Complete 2026-12-24 (1a–1k; 1g skipped) |
| 2 | TorrentEngine protocol layer + libtorrent engine | `breakdown-2.md` | ✅ Complete 2026-12-24 (2a–2k; verified from clean tree, 8/8 scenarios) |
| 3 | Basic UI *(first half of old step 3)* | `breakdown-3.md` | ✅ Complete 2026-12-24 (3a–3f; verified from clean tree, 12/12 scenarios) |
| 4 | AppleScript support *(new)* | `breakdown-4.md` | Decomposed 2026-12-24 (5 pieces 4a–4e, no DECISION pieces) — 4a ✅ (`d5e3824`); SelfTest split ✅ (`863c99b`); 4b ✅ (`7d27241`); XCTest task ✅ (`6674bce`); 4c ✅ (`626d835`); 4d ⏸ **BLOCKED — NEEDS-USER-GRANT** (sdef -2705 defect found + fixed `0a22aca`; the custom-command AE is TCC-gated with -1712, never delivered — needs one user click in Warp); next: user grant → 4d re-run → 4e |
| 5 | Advanced UI *(second half of old step 3)* | `breakdown-5.md` | Requirements recorded 2026-12-24 — awaiting decomposition |
| 6 | Fast, clean shutdown *(was step 4)* | `breakdown-6.md` | Awaiting decomposition |
| 7 | Real-torrent testing *(was step 5)* | `breakdown-7.md` | Awaiting decomposition |

**Renumbering map (2026-12-24, user decisions — recorded in `decisions.md`):** old step 3 "SwiftUI app" was split into **step 3 Basic UI** and **step 5 Advanced UI**; **step 4 AppleScript support** was inserted between them (so it can also drive verification of the advanced UI); old step 4 "Fast, clean shutdown" → **step 6**; old step 5 "Real-torrent testing" → **step 7**. Step files written before the renumbering (notably `breakdown-2.md`) may still reference old step numbers — apply this map. Steps 4–7 are requirements-only for now: decomposition is just-in-time (see the execution protocol above). Step 3 is decomposed (`breakdown-3.md`).
