## Step 5 — Advanced UI

Status: **awaiting decomposition** — requirements recorded 2026-12-24 (user). Per the just-in-time rule (`breakdown.md`), decomposed only after step 4 is fully executed and verified. Index and global execution protocol: `breakdown.md`.

This step is the **second half of the old "Step 3 — SwiftUI app"**, split by user decision on 2026-12-24 (see `decisions.md`). The user's instruction, verbatim:

> "The second part of the split step 3 should be more advanced UI; progress bars for download progress, a way to filter torrents using a textfield for text matching, filters on status (active/downloading/seeding/etc) as well as preferences letting people choose where to save torrents, or an "ask each time" option, as well as anything else you think a modern macOS torrent client should have"

## Requirements

- **Progress bars** for download progress — upgrading step 3's text number.
- **Text-field filter** matching torrent names.
- **Status filters** (active / downloading / seeding / etc.).
- **Preferences** letting the user choose where to save torrents, **including an "ask each time" option**.
- "Anything else you think a modern macOS torrent client should have" — the user explicitly delegated this; the decomposition decides what earns its place.
- Carried forward from the original plan's "Build the SwiftUI app" item (not lost by the split): file picker with priorities, peers/trackers views, settings (download dir, speed limits, DHT), menu-bar/Dock behavior.

## Candidate ideas for the decomposition to consider (suggestions — not requirements)

For the delegated open-ended clause above; the decomposition agent may accept, reject, or expand these:

- Drag-and-drop `.torrent` onto the window; detect magnets on the pasteboard.
- Completion notifications.
- Launch at login; menu-bar extra / mini window.
- Global and per-torrent speed limits.
- Ratio / seeding limits with automatic pause.
- Per-file priority selection (skip individual files).
- Peers and trackers detail views.
- Queueing and auto-manage toggles.
- Sortable columns; keyboard shortcuts.
- Resume/fastresume state persisting across launches.
- Encryption and DHT toggles in preferences.

## Design forks the decomposition MUST resolve first

These are real constraints, not features:

**Fork 1 — App Sandbox.** Allowing arbitrary save locations and an "ask each time" prompt means either a **non-sandboxed** app, or a sandboxed app using `NSOpenPanel` with **security-scoped bookmarks** to persist user-chosen folders. Step 3's fixed Downloads-folder default is compatible with either; this step's "choose where to save" is not. This must be decided before step 5 is decomposed, and it interacts with the project's existing "no Homebrew / no runtime dylibs / self-contained" posture.

**Fork 2 — Interaction with step 6 (Fast, clean shutdown).** Preferences and resume state must **flush before the app exits**, or the "gone the instant you quit" requirement will fight persistence. Step 5 introduces state that must be saved on quit — flagged here so step 6's decomposition (`breakdown-6.md`) knows.

## Out of scope

- AppleScript control → **step 4** (`breakdown-4.md`).
- Quit/shutdown hardening itself → **step 6** (`breakdown-6.md`).