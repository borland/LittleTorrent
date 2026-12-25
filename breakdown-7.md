## Step 7 — Fast, clean shutdown

_Was **step 4** before the 2026-12-24 renumbering, **step 6** before the 2026-12-26 renumbering (maps in `breakdown.md`; recorded in `decisions.md`)._

Status: **awaiting decomposition** — per the just-in-time rule (`breakdown.md`), decomposed only after the previous step is fully executed and verified.

_Pending decomposition._

**Note for the decomposition:** step 5 (Advanced UI, `breakdown-5.md`) introduces persisted state — save-location preferences (possibly "ask each time") and resume/fastresume data — that must **flush before the app exits**, or the "gone the instant you quit" requirement will fight persistence (fork 2, recorded in `breakdown-5.md`). Step 4's AppleScript handlers may also be able to quit or stop the app (`breakdown-4.md`) — teardown must remain clean and prompt on that path too. Step 2's note on `LTSession` `-stop` still applies: it is correct-but-simple for the no-torrents case and this step may rewrite teardown (`breakdown-2.md`, piece 2d).