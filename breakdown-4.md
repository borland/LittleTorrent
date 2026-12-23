## Step 4 — AppleScript support

Status: **awaiting decomposition** — requirements and candidate considerations recorded 2026-12-24 (user instruction; the considerations below are unverified suggestions, not requirements or facts). Per the just-in-time rule (`breakdown.md`), decomposed only after step 3 is fully executed and verified. Index and global execution protocol: `breakdown.md`.

Inserted as a **new step** by user decision on 2026-12-24, immediately after Basic UI (step 3), so that it is available to drive and verify the Advanced UI (step 5) as well — it plays for the UI steps the role the `LT_SELFTEST` harness plays for step 2. (Placement is an interpretation of "after the split step 3"; the user was told so they can correct it.) The user's instruction, verbatim:

> "also insert a new step after the split step 3 called 'AppleScript support'. We will implement applescript support for controlling the app's UI such as listing torrents and performing common actions. You can then use this to interactively test the app without needing full screen recording permission."

## Requirements

- AppleScript support for **controlling the app's UI** — at minimum **listing torrents** and **performing common actions**.
- Stated purpose: **enable interactive testing of the app without requiring full screen recording permission.**
- Usable to drive and verify later UI work (step 5, Advanced UI, and beyond) — that is why this step sits before Advanced UI.

## Candidate considerations for the decomposition (suggestions — not requirements, not verified)

None of the following has been verified against the platform; the decomposition agent may accept, reject, or expand them:

- Whether to expose a custom **scripting definition (`.sdef`)** and implement Apple event handlers, versus relying on whatever SwiftUI/`NSApplication` support exists.
- **Permission model:** sending Apple events to an app generally requires the *sender* to hold Automation (TCC) permission — a one-time prompt, and distinct from Screen Recording. Worth confirming what the user actually avoids needing.
- **Standing hard constraint:** the AppleScript handlers must reach the engine **through the `TorrentEngine` protocol layer** (`app/Sources/Engine/`), never the Obj-C++ bridge directly — the same boundary rule the UI is held to (`plan.md` hard constraints; `decisions.md`).
- Whether "common actions" should mirror step 3's surface: add torrent file / magnet, start, stop, remove including files.
- **Interaction with step 6 (Fast, clean shutdown):** if AppleScript can quit or stop the app, teardown must remain clean and prompt — coordinate with `breakdown-6.md`.
- Whether AppleScript-exposed state (e.g. save-location preferences) ties into step 5's preferences work (`breakdown-5.md`).

## Out of scope

- The Advanced UI itself (progress bars, filters, preferences) → **step 5** (`breakdown-5.md`).