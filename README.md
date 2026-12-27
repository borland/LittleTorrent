# LittleTorrent

A native macOS BitTorrent client. SwiftUI front end, with [libtorrent](https://libtorrent.org) v2.1.3 vendored into the repo and built as a static library that gets linked straight into the app — no Electron, no companion daemons, nothing to install at runtime. Just one `.app` bundle.

<!-- ========================= APP SCREENSHOT =========================
     Placeholder — awaiting the real screenshot. To fill this in:
       1. Add the image to the repo, e.g. docs/screenshot.png
       2. Replace this whole comment block with:

          ![LittleTorrent main window](docs/screenshot.png)
===================================================================== -->

## What you need

**To run it:** an Apple Silicon Mac on macOS 27 or later. That's it — libtorrent is compiled in, Boost is headers-only, and the app is ad-hoc signed (no developer certificate, no App Sandbox, no entitlements).

**To build it:** Apple Silicon Mac with full Xcode (not just Command Line Tools — `xcodebuild` is required). You do NOT need to install CMake, Boost, or XcodeGen by hand: the scripts in `scripts/` fetch pinned, checksum-verified copies of CMake 4.5.2, Boost 1.93.0 headers, and XcodeGen 2.49.1 into `.cache/` and `vendor/boost/` as needed. The libtorrent source itself is a git submodule (`vendor/libtorrent`, pinned at v2.1.3) with one nested submodule the build needs (`deps/try_signal`) — clone with `--recurse-submodules`.

## Using it

### Adding torrents

Three ways in:

- The toolbar **+** menu: **Add Torrent File…** or **Add Magnet Link…**.
- Drag a `.torrent` file onto the torrent list.
- Click a `magnet:` link in your browser, or double-click a `.torrent` file in Finder — after you register LittleTorrent as the default handler (Preferences → **Register as Default Handler…**; macOS makes you confirm the final choice).

### The library

The main window is a list with **Name**, **Status**, and **Progress** columns — column widths are drag-resizable and remembered. The toolbar has a name filter, a status filter (All, Active, Downloading, Seeding, Paused, Queued, Stopped, Checking, Fetching metadata), and a sort menu (Added Order, Name, Progress, State).

Right-click a torrent for: **Start**, **Pause**, **Stop**, **Properties**, **Reveal in Finder**, **Remove**, and **Remove & Delete Files**. The toolbar's **Properties** and **Reveal in Finder** buttons apply to your selection the same way Finder's do. Stop is the careful one: it saves resume data before dropping the torrent from the list, so progress survives.

### Preferences

- **Save location** — ask for a folder each time, or always save to one folder you pick.
- **Prevent sleep** — keep the Mac awake while downloading, or while downloading *or* seeding, or never.
- **Torrent queue** — caps on simultaneous downloads (default 3) and seeds (default unlimited); each has an Unlimited switch.
- **Default handler** — register the app for magnet links and `.torrent` files.
- **Licenses** — the app's MIT license plus the notices for everything that ships inside the bundle.

### Dock badge and rates

The Dock icon shows the global download and upload rates as small text over the bottom of the icon, Transmission-style, and hides itself when both rates are zero.

### AppleScript

LittleTorrent has a small scripting dictionary ("LittleTorrent Suite"): `list torrents`, `count torrents`, `add torrent file`, `add magnet`, `start`, `stop`, `remove`, and `remove and delete files`. The standard `quit` works too. Every command replies with a record envelope: `rslt` is `"ok"` or `"error"`, `rval` carries the value (a list of torrent records, a count, or a new torrent's id), and `rerr` carries the error message on failure. There's no scripting command for Pause, and `stop` means "save resume data, then remove".

```applescript
tell application "LittleTorrent"
	activate
	add magnet "magnet:?xt=urn:btih:0000000000000000000000000000000000000000"
	list torrents -- → record with rslt:"ok" and rval: a list of torrent records
end tell
```

Or from a shell:

```sh
osascript -e 'tell application "LittleTorrent" to count torrents'
```

## Building it

From a clean checkout, on Apple Silicon with Xcode installed:

```sh
git clone --recurse-submodules <repo-url>
cd LittleTorrent

# 1. Vendor the Boost headers (pinned 1.93.0, checksum-verified)
./scripts/vendor-boost.sh

# 2. Build the vendored libtorrent as a static library
#    (fetches CMake 4.5.2 itself; a few minutes on first run)
./scripts/build-engine.sh

# 3. Generate the Xcode project (fetches XcodeGen 2.49.1 itself)
./scripts/generate-app-project.sh

# 4. Debug build
xcodebuild -project app/LittleTorrent.xcodeproj \
  -scheme LittleTorrent \
  -derivedDataPath build/DerivedData \
  -configuration Debug build
```

Or skip all of the above and run **`./scripts/build-release.sh`** — it does every step (fetch, engine build, project generation, Release build, signature verification) and leaves a ready-to-run bundle at `build/LittleTorrent.app`. It's idempotent: re-running it is cheap, and its Release artifacts live in `build/ReleaseDerivedData/` so they never disturb the Debug build below.

**Tests** come in two flavors:

```sh
# Unit tests (XCTest) — note the scheme: the LittleTorrent scheme has
# no test action; the test action lives on LittleTorrentTests.
xcodebuild test -project app/LittleTorrent.xcodeproj \
  -scheme LittleTorrentTests \
  -derivedDataPath build/DerivedData

# Headless selftests — six scenarios: session, addremove, alerts,
# resume, scriptingeA, library.
./scripts/run-selftest.sh session
```

Gotchas worth knowing before you start:

- **`app/project.yml` is the single source of truth for the Xcode project.** `app/LittleTorrent.xcodeproj` and `app/Info.plist` are generated artifacts, gitignored on purpose. Change the spec and re-run `generate-app-project.sh`; never hand-edit the generated project.
- **`run-selftest.sh` does not build anything.** It runs whatever Debug app sits at `build/DerivedData/...`. After changing sources, rebuild first — otherwise you're testing a stale binary and the results lie.
- **The scheme split:** build/run with the `LittleTorrent` scheme, XCTest with the `LittleTorrentTests` scheme. Running tests through the app scheme won't work — it has no test action.
- **Deployment target must stay consistent:** macOS 27.0 appears in `app/project.yml`, the generated Info.plist, and `scripts/build-engine.sh`. If they drift, you get linker warnings about objects built for a newer macOS.
- **Signing is ad-hoc by default** (`CODE_SIGN_IDENTITY: "-"`). To build with a real identity for distribution: `LT_CODE_SIGN_IDENTITY="Developer ID Application: Your Name (TEAMID)" ./scripts/build-release.sh`.

## License

MIT — see [LICENSE](LICENSE). Bundled-component notices ship inside the app (Preferences → Licenses).
