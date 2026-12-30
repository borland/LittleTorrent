# LittleTorrent — Release Process

How to cut a release, written after cutting **v0.9.1** (2026-12-31). A future agent should be
able to repeat it from this file alone. Earlier tags exist (`v0.9.0`, `v0.0.4`) — check
`git tag -l` before assuming a release is the first one; the release notes should describe
what changed since the previous tag, not restate what the app is.

Repo: `https://github.com/borland/LittleTorrent` — push to `main`, publish via `gh`.
Author identity: commits carry **no** attribution trailer; the user is the sole author
(`Orion Edwards <orion.edwards@gmail.com>`). See `decisions.md`.

## 0. Pre-flight

```sh
git status --short          # clean tree
git fetch origin
git rev-list --left-right --count origin/main...main   # know what you are pushing
gh auth status              # account must have `repo` scope
```

The work being released should already be committed and pushed; a release tag points at a
commit, not at a working tree.

## 1. Bump the version — in `app/project.yml`, NOT `app/Info.plist`

**This is the one that will bite you.** `app/Info.plist` is *generated* by XcodeGen from the
`info:` block in `app/project.yml`, and it is listed in `.gitignore`. Editing the plist
directly compiles, appears to work, and is silently overwritten the next time the project is
regenerated — and it is never committed, so the bump vanishes from history entirely.

Add or update these two keys under `info.properties` in `app/project.yml`:

```yaml
CFBundleShortVersionString: "0.9.1"   # what the user sees (About, Get Info)
CFBundleVersion: "1"                   # integer build number
```

Regenerate and confirm the value actually lands:

```sh
./scripts/generate-app-project.sh
/usr/bin/grep -A1 CFBundleShortVersionString app/Info.plist
```

Then commit `app/project.yml` (and the backlog docs). Keep the short version in step with the
git tag and the GitHub release name.

## 2. Build the release bundle

```sh
./scripts/build-release.sh
```

One command, idempotent and safe to re-run: it fetches the pinned dependencies (checksum-
verified), builds the libtorrent static library, regenerates the Xcode project, builds the
Release `.app`, verifies the signature, and copies the result to a stable path:

    build/LittleTorrent.app

Signing is **ad-hoc by default** (matching `project.yml`). To build with a real identity:

```sh
LT_CODE_SIGN_IDENTITY="Developer ID Application: Your Name (TEAMID)" ./scripts/build-release.sh
```

That overrides `CODE_SIGN_IDENTITY` for the invocation only; `project.yml` is not modified.

Confirm the bundle is the version you think it is:

```sh
/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" \
  build/LittleTorrent.app/Contents/Info.plist
codesign --verify --verbose build/LittleTorrent.app
```

## 3. Zip it — with `ditto`, not `zip`

```sh
ditto -c -k --keepParent build/LittleTorrent.app build/LittleTorrent-0.9.1.zip
```

`ditto -c -k --keepParent` preserves the bundle's structure, symlinks and permissions and
keeps `LittleTorrent.app/` as the single top-level entry, so the zip unzips to one app.
Plain `zip` mangles some of this. `build/` is gitignored, so the zip never dirties the tree.

## 4. Push, then publish

```sh
git push origin main

gh release create v0.9.1 build/LittleTorrent-0.9.1.zip \
  --title "LittleTorrent 0.9.1" \
  --notes-file -        # pipe the notes in on stdin, or use --notes
```

`gh release create` creates the `v0.9.1` tag from `main` if it does not already exist.

Verify afterwards:

```sh
gh release view v0.9.1
gh release view v0.9.1 --json assets -q '.assets[].name'
```

The asset must be listed, and the notes must not still describe a previous release.

## Release notes

Summarise what the app does for a first release, or what changed since the last tag for a
subsequent one — draw the content from `improvements.md`, whose ✅ DONE entries record the
user's verbatim request plus a high-level summary of what actually landed. Write for a person
downloading the app, not for a reviewer of the diff: features and what they do, not commits.

## Known gaps

- **Not notarized, and not notarizable on a free account.** Notarization requires a
  *Developer ID Application* certificate, which only the paid Apple Developer Program
  ($99/yr) issues; Apple's notarization doc explicitly disqualifies ad-hoc signatures
  ("Don't use a Mac Distribution, ad hoc, Apple Developer, or local development
  certificate"). The notary service itself is free — the membership is the cost. If the
  membership is ever taken out, the change is: sign with the Developer ID identity via
  `LT_CODE_SIGN_IDENTITY`, enable Hardened Runtime, then `notarytool submit` +
  `stapler staple`. Until then, users on other Macs must clear the quarantine attribute
  themselves (`xattr -d com.apple.quarantine LittleTorrent.app`); on macOS 15+ the
  right-click→Open bypass is gone, so it is System Settings → Privacy & Security →
  "Open Anyway", or the `xattr` route, which is the more reliable one for an ad-hoc
  signature (the signature differs per build, so "Open Anyway" approvals do not stick).
- **No changelog file in the repo.** The release notes on GitHub are the changelog.
- **No CI.** Every step above is manual.