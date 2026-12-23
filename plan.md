# LittleTorrent — Plan & Checkpoint

## Framing

LittleTorrent is a native macOS BitTorrent client being built from scratch in **Swift + SwiftUI**. It exists because existing clients fail on two axes: Transmission (ugly UI; hangs 30+ s on quit) and qBittorrent (janky cross-platform Qt UI). The goal is a polished, first-class Mac app with a battle-tested torrent core, running as a **single self-contained in-process app** — no daemons, gone the instant you quit.

This file is a **checkpoint for resuming across sessions/days.** Read it together with `decisions.md`.

**Decision-tracking rule:** `decisions.md` is the authoritative record. Whenever **the user** makes a decision, append it there with a concise rationale. This plan summarizes state and next steps; `decisions.md` holds the durable log. Do not re-litigate decisions already recorded there.

## Hard constraints (shape all work)

- **No daemon / in-process only.** Single app; on quit everything must terminate immediately (no lingering process, no multi-second hang). We control shutdown.
- **Native, polished Mac UI.** No cross-platform-toolkit feel.
- **Core = libtorrent (2.x), compiled from source.** Vendored as source, statically linked with the Xcode toolchain. **No Homebrew / package manager / runtime dylibs.**
- **Own thin Objective-C++ bridge.** Do not adopt existing wrappers (unlicensed / unproven). Canopy's architecture is a reference only — its code is unlicensed, so do not copy it. The bridge is an implementation detail of the macOS engine — UI code never touches it directly (next constraint).
- **Engine abstraction.** The UI interacts only with one or more Swift `TorrentEngine` protocols — never with the bridge/libtorrent directly. The engine must be swappable (initial: libtorrent + platform crypto; future candidates: home-grown engine, or libtorrent + OpenSSL engine), and the architecture must carry to Windows with a different UI layer. Rationale in `decisions.md`.

## Done so far

- Researched core-engine options and chose **libtorrent compiled from source**. Rejected: swift-torrent, libtransmission, write-our-own, Homebrew libtorrent, existing Swift wrappers, Canopy-as-foundation (full rationale in `decisions.md`).
- Dev environment (Swift + Xcode, macOS arm64) verified working.
- Investigated **Canopy** → reference only; not a foundation or an app (unlicensed, unproven, Homebrew-dependent, qBittorrent-style UI).
- Verified **libtorrent does not vendor its own build dependencies.**
- Cloned **libtorrent RC_2_1** (v2.1.3, commit `f842b09`) into `vendor/libtorrent`.
- **Resolved the build/vendoring strategy** (verified against source, full rationale in `decisions.md`):
  - **Crypto = built-in, no OpenSSL vendored.** CommonCrypto SHA-1 on macOS (auto-selected); MSE/PE peer-protocol encryption (the hard requirement) is fully in-tree — RC4 in `src/pe_crypto.cpp` + Boost.Multiprecision DH fallback. Known limitations: no `https://` tracker announces, no BT-over-SSL; BoringSSL can be vendored later as a compile-time switch if ever needed.
  - **Boost = headers-only** (≥ 1.69: everything libtorrent uses is header-only; CMake links `Boost::headers`). Vendor the `boost/` tree from a pinned official release.
  - **CMake** builds libtorrent as a **static library** — pinned v4.5.2 tarball fetched by a committed script into gitignored `.cache/` (verified: Xcode 27.2 does *not* ship CMake); tests/examples/tools/python-bindings/webtorrent OFF.
- **App architecture decided**: Swift UI interacts only through `TorrentEngine` protocol(s) — a swappable engine abstraction (initial: libtorrent + CommonCrypto; future: home-grown or libtorrent+OpenSSL engine; portable shape for a Windows app with a different UI layer). Full rationale in `decisions.md`.

## Next steps

1. **Scaffold the project**: `git init` the repo; Xcode app target (Swift/SwiftUI) + vendored libtorrent building statically via CMake; vendor Boost headers (pinned release ≥ 1.69, latest stable); confirm a clean from-source build on macOS arm64 with Xcode 27's toolchain (watch for compiler-compatibility issues).
2. **Design + implement the `TorrentEngine` protocol layer + the libtorrent engine behind it**: define the Swift protocol(s) around UI needs — session lifecycle/settings, add/remove torrents (file + magnet), alerts (progress/completion), status, file priorities/selection, piece status, peers, trackers, speed limits, queueing, fastresume, engine capabilities — then implement via a thin, mechanical Obj-C++ bridge. The protocol(s) are the stable boundary; no libtorrent or crypto-backend details leak into Swift.
3. **Build the SwiftUI app** against the `TorrentEngine` protocol only: torrent list (progress/speed/ratio/ETA), add torrent, file picker with priorities, peers/trackers views, settings (download dir, speed limits, DHT), menu-bar/Dock behavior.
4. **Guarantee fast, clean shutdown** (in-process teardown; app gone on quit).
5. **Test against real torrents** — including encrypted/PEX torrents and magnet links. (Note: with built-in crypto, `https://` tracker announces won't work — test torrents should use `http://` announces, magnets, and DHT.)

   **Fixtures (user, 2026-12-24) — public torrents from linuxtracker.org:**
   - **Primary: `alpine-standard-3.24.1-x86_64.iso`** — info-hash `F6A86EEE64D65F3F970F22F64E584DFBF3A76D84`
     - torrent file: https://linuxtracker.org/torrents/f6a86eee64d65f3f970f22f64e584dfbf3a76d84/download/
     - magnet: `magnet:?xt=urn:btih:F6A86EEE64D65F3F970F22F64E584DFBF3A76D84&dn=alpine-standard-3.24.1-x86_64.iso`
   - **Secondary — only if extra confidence is needed: `debian-13.8.0-arm64-netinst.iso`** — info-hash `44F71FBAAB6C1D4293944613B83E93DA21E7A92E`
     - torrent file: https://linuxtracker.org/torrents/44f71fbaab6c1d4293944613b83e93da21e7a92e/download/
     - magnet: `magnet:?xt=urn:btih:44F71FBAAB6C1D4293944613B83E93DA21E7A92E&dn=debian-13.8.0-arm64-netinst.iso`

   **Caveat (user): these are real torrents.** Seed/peer availability is **not guaranteed** and download duration is **unknown**. A test that stalls or reports zero peers is not evidence of a bug — assertions must tolerate "no peers yet" and must not require completion within a fixed timeout. Start with alpine; escalate to debian only when more confidence is wanted.

   Also verify during this step whether linuxtracker's announce URLs are `http://` (compatible with built-in crypto) or `https://` (would not work — see the crypto limitation above).

## Open questions / blockers

- None blocking. Architecture direction is decided (`TorrentEngine` abstraction, see `decisions.md`); the exact protocol surface/decomposition gets designed when implementation starts. Minor: exact pinned Boost version + Xcode-27 clang compatibility of libtorrent 2.1.3 — verify during scaffolding.

## Key references

- Decisions: `decisions.md` (authoritative; records user-made decisions).
- Canopy — architecture/pitfalls reference only, **do not copy code** (unlicensed): https://github.com/Djozman/Canopy
- libtorrent build docs (dependencies, CMake/b2 options): `docs/building.rst` in the libtorrent repo (RC_2_1 branch).