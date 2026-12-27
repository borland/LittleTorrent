# <img src="./icon.png" height="36" style="vertical-align: middle;" /> LittleTorrent

LittleTorrent is a native macOS BitTorrent client. It has a SwiftUI front end, and uses [libtorrent](https://libtorrent.org) as the engine.

It is designed to be small, simple and self-contained. It deliberately has no background services, web-servers or other things like that; When you quit the application, it shuts down and is gone.

![Screenshot of the main LittleTorrent application screen, downloading an Ubuntu Torrent with an Omarchy Torrent queued](./screenshot-1.png)

## There are many like it but this one is mine

Before creating LittleTorrent, I mostly used [Transmission](https://transmissionbt.com/), and LittleTorrent's UI is definitely inspired by it. However Transmission has an annoying behavior where it hangs for 30 or so seconds when you ask it to shut down, and more recently has shown some other bugs such as torrents hanging at 99.9%. 

I looked around for alternatives and found that the next most popular one seems to be [qbittorrent](https://www.qbittorrent.org/). While I don't doubt that it is technically great, it's a cross platform linux-inspired app with a UI that only a developer could love.

I have fond memories of [utorrent](https://www.utorrent.com/) from 15-20 years ago when it was small, self-contained and efficient, but nowadays it's paid or has advertising.

**I wanted something simple, easy to use, which looked nice on my Mac, and which shut down quickly and didn't leave things running in the background.**

I'd also had some decent success with Qwen4-35B-A3B running locally on my mac, and I wanted to see if I could push it and build something more substantial. I don't have anything close to the amount of spare time it would take to build something like LittleTorrent by hand, but I thought perhaps I could babysit an LLM and see how that would go.

As it turns out, it went very well! The app was built **entirely** on my mac by the Qwen4-35B-A3B using Claude Code as the harness. I used [oMLX](https://omlx.ai/) as the local AI engine. I gave it architectural directions, guidance and an extensive list of [improvements](./agent-instructions/improvements.md) to make, but I wrote no code myself and only intermittently looked at the code, until the end where I did a final quick review pass to confirm there was nothing unexpected or unwanted.

## Installation

You need an Apple Silicon Mac on macOS 27 or later. That's it.

1. Download the latest [release](https://github.com/borland/LittleTorrent/releases)
2. Unzip the zip file
3. The app is not notarized, so you'll need to remove the quarantine attribute by running `xattr -r -d com.apple.quarantine ./LittleTorrent.app`
4. Drag LittleTorrent to your Mac's `Applications` folder and Open it.

## Using LittleTorrent

### Getting Started

The easiest way to get started is to open the Settings screen, and click **Register as Default Handler...**. Then click a link in your web browser and open it in LittleTorrent. The torrent should automatically start downloading to your downloads folder, and you're off!

Alternatively you can drag/drop torrent files or links onto the main window, or click the **+** button on the toolbar, and provide a magnet link or torrent file.

### The Main screen

The main window is a list with **Name**, **Status**, and **Progress** columns — column widths are drag-resizable and remembered. The toolbar has a name filter, a status filter (All, Active, Downloading, Seeding, Paused, Queued, Stopped, Checking, Fetching metadata), and a sort menu (Added Order, Name, Progress, State).

Right-click a torrent for: **Start**, **Pause**, **Stop**, **Properties**, **Reveal in Finder**, **Remove**, and **Remove & Delete Files**. The toolbar's **Properties** and **Reveal in Finder** buttons apply to your selection the same way Finder's do.

### Settings

LittleTorrent allows you to change the following options:

- **Save location** — ask for a folder each time, or always save to one folder you pick (defaults to your downloads folder).
- **Prevent sleep** — keep the Mac awake while downloading, or while downloading *or* seeding, or never.
- **Torrent queue** — Allows you to control the number of simultaneous downloads (default 3) and seeds (default unlimited).
- **Default handler** — register the app for magnet links and `.torrent` files.
- **Licenses** — the app's MIT license plus the notices for everything that ships inside the bundle.


### AppleScript

I wanted the AI to be able to interactively test the app, but Claude Code's "computer use" skill doesn't work with local models, and requires very broad privileges to my Mac, which I didn't want to give it. I instead got it to add AppleScript support, which it could then use in later steps to verify UI behaviour. 

🤖 **AI wrote this section:**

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

🤖 **AI wrote this section:**

You need an Apple Silicon Mac with full Xcode (not just Command Line Tools — `xcodebuild` is required).
You do NOT need to install CMake, Boost, or XcodeGen by hand: the scripts in `scripts/` fetch pinned, checksum-verified copies of CMake 4.5.2, Boost 1.93.0 headers, and XcodeGen 2.49.1 into `.cache/` and `vendor/boost/` as needed. The libtorrent source itself is a git submodule (`vendor/libtorrent`, pinned at v2.1.3) with one nested submodule the build needs (`deps/try_signal`) — clone with `--recurse-submodules`.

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

# Headless selftests (integration tests) — six scenarios: session, addremove, alerts,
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

LittleTorrent is licensed under the [MIT License](LICENSE). Licenses for third-party components such as LibTorrent ship inside the application, or are in [licenses-full.txt](./app/Resources/licenses-full.txt)
