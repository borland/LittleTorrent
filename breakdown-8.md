## Step 8 — Real-torrent testing

_Was **step 5** before the 2026-12-24 renumbering, **step 7** before the 2026-12-26 renumbering (maps in `breakdown.md`; recorded in `decisions.md`)._

Status: **awaiting decomposition** — per the just-in-time rule (`breakdown.md`), decomposed only after the previous step is fully executed and verified.

_Pending decomposition._

**Test fixtures (linuxtracker.org) are recorded in `plan.md`** — "Next steps" item 8: the alpine ISO (primary) and debian ISO (secondary), with info-hashes, download URLs, magnets, and the real-torrent caveat (seed/peer availability is **not guaranteed**; assertions must tolerate "no peers yet" and must not require completion within a fixed timeout). `plan.md` deliberately stays the home of the fixtures — it is the cross-session checkpoint — and this file points at them rather than duplicating.

Also relevant to the decomposition:

- Step 2's selftests are **network-independent by design** and must stay that way (`breakdown-2.md`, cross-step assumptions); the alpine/debian fixtures are exercised **for real here**, whereas step 2 used the alpine magnet only as a *magnet-add* smoke.
- This step must confirm whether linuxtracker's announce URLs are `http://` (compatible with built-in crypto) or `https://` (would not work — see the crypto limitation in `plan.md` / `decisions.md`).