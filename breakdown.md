# LittleTorrent — Execution Breakdown

Decomposition of `plan.md`'s next steps into small, sequentially executable pieces. Each piece targets ~20 minutes of focused work — **a goal, not a cap** (user, 2026-12-24): the hard boundary is one subagent session / one context window, so the execution loop never crosses autocompact boundaries. Prefer natural, stop-safe chunks; estimates are guidance.

Status: **STEP 1 COMPLETE** (2026-12-24) — 1a ✅, 1b ✅, 1c ✅, 1d ✅, 1e ✅, 1f ✅, 1h ✅, 1i ✅, 1j ✅, 1k ✅; **1g skipped (not needed — libtorrent compiled with zero patches)**. The scaffolding builds and verifies end to end from a clean tree in ~42 s.

**STEP 2 DECOMPOSED 2026-12-24** — 11 pieces, **2a–2k**. Progress: **2a ✅** (the only DECISION — **Q1(a) single app target + directory discipline, Q2(b) `TorrentEngine` + `Torrent` role split, Q3(b) serial queue + async/await**), **2b ✅** (pure-Swift protocol + value types), **2c ✅** (selftest harness + nullability fix), **2d ✅** (bridge: session lifecycle + capabilities — required an orchestrator build-settings decision, see `decisions.md`), **2e ✅** (add/remove torrents + lookup; new `addremove` selftest), **2f ✅** (alerts + status snapshots + event loop — **completed in one session, no 2f-1/2f-2 split needed**; new `status` and `alerts` selftests, with non-vacuity proven by mutation testing), **2g ✅** (file priorities/selection + piece status; new `files` selftest and a verified multi-file fixture, non-vacuity proven by **three** independent mutations), **2h ✅** (peers + trackers; new `peers` selftest using magnet `tr=` params on a reserved `.invalid` host, non-vacuity proven by **four** mutations), **2i ✅** (speed limits + queueing; new `limits` selftest, non-vacuity proven by **seven** mutations — **its spec's literal "pause → state is paused" turned out to be false** and was resolved as a flagged deviation), **2j ✅** (fastresume + session-state persistence; new `resume` selftest, non-vacuity proven by **nine** mutations, and it closed the UTF-8 follow-up that had been open across four pieces). **STEP 2'S IMPLEMENTATION IS COMPLETE — all 2b–2i stubs are filled. Next up: 2k**, the clean-pipeline end-to-end re-verification, after which step 2 is done and step 3 gets decomposed.

**⚠️ Record correction (2026-12-24, found during 2j):** `test/fixtures/test1.torrent` is **MULTI-FILE** (4 files, 104485 bytes, 7 pieces), not single-file as the decomposition notes and several later specs claimed. It still has **zero `announce` keys**, so network independence is unaffected. `test/fixtures/` now holds **two** multi-file fixtures (`test1.torrent` v1, `multifile.torrent` v2). Corrected at the source in `breakdown-2.md`. Decomposition is **just-in-time** (user decision, 2026-12-24): a step gets decomposed only after the previous step has been fully executed and verified. Steps 3–7: awaiting decomposition (requirements recorded 2026-12-24; see the pointer table below).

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
| 2 | TorrentEngine protocol layer + libtorrent engine | `breakdown-2.md` | In progress — 2a–2j ✅ (implementation complete); next 2k, the final verification |
| 3 | Basic UI *(first half of old step 3)* | `breakdown-3.md` | Requirements recorded 2026-12-24 — awaiting decomposition |
| 4 | AppleScript support *(new)* | `breakdown-4.md` | Requirements recorded 2026-12-24 — awaiting decomposition |
| 5 | Advanced UI *(second half of old step 3)* | `breakdown-5.md` | Requirements recorded 2026-12-24 — awaiting decomposition |
| 6 | Fast, clean shutdown *(was step 4)* | `breakdown-6.md` | Awaiting decomposition |
| 7 | Real-torrent testing *(was step 5)* | `breakdown-7.md` | Awaiting decomposition |

**Renumbering map (2026-12-24, user decisions — recorded in `decisions.md`):** old step 3 "SwiftUI app" was split into **step 3 Basic UI** and **step 5 Advanced UI**; **step 4 AppleScript support** was inserted between them (so it can also drive verification of the advanced UI); old step 4 "Fast, clean shutdown" → **step 6**; old step 5 "Real-torrent testing" → **step 7**. Step files written before the renumbering (notably `breakdown-2.md`) may still reference old step numbers — apply this map. Steps 3–7 are requirements-only for now: decomposition is just-in-time (see the execution protocol above).
