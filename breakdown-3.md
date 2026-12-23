## Step 3 — Basic UI

Status: **awaiting decomposition** — requirements recorded 2026-12-24 (user). Per the just-in-time rule (`breakdown.md`), this step gets its pieces only after step 2 (`breakdown-2.md`) is fully executed and verified. Index and global execution protocol: `breakdown.md`.

This step is the **first half of the old "Step 3 — SwiftUI app"**, split by user decision on 2026-12-24 (see `decisions.md`). The user's instruction, verbatim:

> "Also split step 3 into two. The first step should be a basic UI with a list of torrents, supporting adding torrent files and/or magnet links. It should just show the name of the torrent with download progress as a text number, and files should download into the user's Downloads folder. It should include the ability to start/stop/remove torrents and their downloaded files."

## Requirements

- A **list of torrents**.
- **Add torrent files and/or magnet links.**
- Each row shows the **torrent name** and **download progress as a text number** — explicitly *not* a progress bar; progress bars belong to step 5 (Advanced UI, `breakdown-5.md`).
- Files download into the **user's Downloads folder**.
- Ability to **start / stop / remove** torrents, **including removing their downloaded files**.

## Dependencies

- **Step 2 must be complete** (`breakdown-2.md`): the UI builds against the frozen `TorrentEngine` / `Torrent` protocol surface (piece 2b) only — add from `.torrent` `Data` and from magnet `String`, remove with a delete-files option, per-torrent status (name, progress, state), pause/resume.
- The protocol surface is frozen at 2b's commit. If step 3 needs a member the surface lacks, it comes back through the orchestrator as an approved boundary change — never a bridge-side ad-hoc (per `breakdown-2.md`'s cross-step assumptions).
- The fixed Downloads-folder default is compatible with **either** App Sandbox posture (sandboxed or not), so step 3 does not force the sandbox decision that step 5's save-location preferences will (`breakdown-5.md`, fork 1).

## Explicitly out of scope (later steps)

- Progress bars, text/status filters, save-location preferences, and everything else a modern macOS client should have → **step 5** (`breakdown-5.md`).
- AppleScript control of the UI → **step 4** (`breakdown-4.md`).
- Quit/shutdown hardening → **step 6** (`breakdown-6.md`).