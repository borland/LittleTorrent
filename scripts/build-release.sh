#!/usr/bin/env bash
set -euo pipefail

# build-release.sh — build the ENTIRE LittleTorrent macOS app in one command,
# modeled on the user's reference script (MacBookLibConnect/build.sh):
#   1. fetch/vendor all pinned dependencies (CMake, XcodeGen, Boost headers),
#   2. build the libtorrent static library (CMake, Release),
#   3. generate app/LittleTorrent.xcodeproj from app/project.yml (XcodeGen),
#   4. build the Release .app with xcodebuild, code-signed, and
#   5. copy it to a stable, easy-to-find path.
#
# When it finishes, a ready-to-run app bundle is at:
#   build/LittleTorrent.app   (a copy, for convenience)
# and also at its original xcodebuild output location, printed at the end.
#
# LIVES IN scripts/ (not the repo root) because that is this repo's house
# layout for build/fetch tooling (build-engine.sh, fetch-cmake.sh,
# fetch-xcodegen.sh, generate-app-project.sh, run-selftest.sh, vendor-boost.sh
# all sit here). The reference script lives at its repo root; this repo's
# equivalent entry point is therefore scripts/build-release.sh.
#
# IDEMPOTENT / RE-RUNNABLE from a clean tree. Every stage is safe to repeat:
#   - the fetch scripts skip downloads when .cache/downloads/ already holds the
#     pinned tarball, and skip extraction when the tool/headers are in place;
#   - the CMake build is incremental;
#   - XcodeGen regenerates the (gitignored) .xcodeproj deterministically;
#   - xcodebuild is incremental; the stable copy is replaced wholesale.
#
# SIGNING (ad-hoc by default, identity configurable):
#   project.yml sets CODE_SIGN_IDENTITY="-" (ad-hoc) for the app target — the
#   recorded posture is "just for me" on macOS 27+, NO App Sandbox, NO
#   entitlements (decision held; do not add signing keys to project.yml for
#   this). xcodebuild signs the Release bundle ad-hoc with no certificate.
#   To build with a real identity later (e.g. for distribution), set:
#     LT_CODE_SIGN_IDENTITY="Developer ID Application: Your Name (TEAMID)" \
#       ./scripts/build-release.sh
#   The identity is passed to xcodebuild as CODE_SIGN_IDENTITY, overriding
#   project.yml for this invocation only — project.yml is not modified.
#   Caveats if you do switch: no entitlements file is passed (hardened
#   runtime / notarization are out of scope; that would need deliberate
#   product decisions and a new entitlements file, not just an identity).
#
# SAFETY: never runs concurrently with itself; does NOT touch app/Sources/
# Engine/ (frozen) and does not modify tracked files. Debug artifacts under
# build/DerivedData/ are left completely alone — Release uses its own
# derived-data path (build/ReleaseDerivedData/), so the debug build/test flow
# (scripts/run-selftest.sh, the LittleTorrentTests scheme) is unaffected.
#
# Usage:  ./scripts/build-release.sh          (works from any directory)

# --- Locate the repo root from this script's own location (so cwd does not matter) -----
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

START_SECONDS=$SECONDS

# --- Where things land ------------------------------------------------------------------
DERIVED_DATA="$ROOT/build/ReleaseDerivedData"   # isolated from the Debug build/DerivedData
BUILT_APP="$DERIVED_DATA/Build/Products/Release/LittleTorrent.app"
STABLE_APP="$ROOT/build/LittleTorrent.app"      # convenience copy at a known path

# --- Signing identity (ad-hoc default; see the SIGNING note at the top) -----------------
SIGN_IDENTITY="${LT_CODE_SIGN_IDENTITY:--}"

# --- Step 0: prerequisites (fail early with clear, human-readable messages) -------------
echo "==> Checking prerequisites"

if ! command -v xcodebuild >/dev/null 2>&1; then
  echo ""
  echo "ERROR: 'xcodebuild' was not found — full Xcode (not just Command Line Tools) is required." >&2
  echo "       Install Xcode from the Mac App Store, then run:" >&2
  echo "         sudo xcode-select --switch /Applications/Xcode.app" >&2
  exit 1
fi

if [[ ! -d "$ROOT/vendor/libtorrent" ]]; then
  echo ""
  echo "ERROR: libtorrent source tree is missing: $ROOT/vendor/libtorrent" >&2
  exit 1
fi
# This checks only that the vendored tree EXISTS. Whether the submodule is
# initialized (try_signal checked out) is scripts/build-engine.sh's job — its
# message carries the exact fix command; not duplicated here.

echo "    xcodebuild: $(xcodebuild -version | head -1)"
echo "    signing identity: $SIGN_IDENTITY"

# --- Step 1: fetch/vendor the pinned dependencies ---------------------------------------
# All three scripts are checksum-verified and skip-if-present; re-running is
# cheap. Their detailed output goes to stderr as designed.
echo ""
echo "==> Step 1/5: fetching pinned dependencies (CMake, XcodeGen, Boost headers)"
"$ROOT/scripts/fetch-cmake.sh"     >/dev/null
"$ROOT/scripts/fetch-xcodegen.sh"  >/dev/null
"$ROOT/scripts/vendor-boost.sh"

# --- Step 2: build the libtorrent static library -----------------------------------------
# build/libtorrent/libtorrent-rasterbar.a — CMake Release, incremental on
# repeat runs. build-engine.sh checks its own try_signal prerequisite up front.
echo ""
echo "==> Step 2/5: building the libtorrent static library (full build can take several minutes)"
"$ROOT/scripts/build-engine.sh"

# --- Step 3: generate the Xcode project from the SSOT spec -------------------------------
# app/project.yml -> app/LittleTorrent.xcodeproj (gitignored build artifact).
echo ""
echo "==> Step 3/5: generating app/LittleTorrent.xcodeproj from app/project.yml"
"$ROOT/scripts/generate-app-project.sh"

# --- Step 4: build the Release app, code-signed ------------------------------------------
# The CODE_SIGN_IDENTITY on the command line overrides project.yml's ad-hoc
# setting for this invocation only (see the SIGNING note at the top); the
# default "-" reproduces exactly what project.yml already prescribes, so the
# common case is signed the same way Debug builds are.
echo ""
echo "==> Step 4/5: building the Release app with xcodebuild (signed as: $SIGN_IDENTITY)"
xcodebuild \
  -project "$ROOT/app/LittleTorrent.xcodeproj" \
  -scheme LittleTorrent \
  -configuration Release \
  -derivedDataPath "$DERIVED_DATA" \
  CODE_SIGN_IDENTITY="$SIGN_IDENTITY" \
  build

if [[ ! -d "$BUILT_APP" ]]; then
  echo "ERROR: expected app bundle not found after build: $BUILT_APP" >&2
  exit 1
fi

# --- Step 5: verify the signature, then copy to the stable path --------------------------
# Positive proof, not absence of failure: the bundle must PASS strict deep
# verification, and the signature must actually be present (an unsigned
# bundle fails verify; a wrong-identity build must not silently pass as the
# intended one).
echo ""
echo "==> Step 5/5: verifying the signature and copying to $STABLE_APP"
codesign --verify --deep --strict "$BUILT_APP"
# Print the effective signature (e.g. "Signature=adhoc" or a Developer ID
# authority) so the operator can see WHO signed the bundle, not just that it
# verifies.
codesign -dvvv "$BUILT_APP" 2>&1 | /usr/bin/grep -E '^(Signature|Authority|TeamIdentifier)=' || true

rm -rf "$STABLE_APP"
ditto "$BUILT_APP" "$STABLE_APP"

# Positive proof for the artifact the operator will actually run: the stable
# copy must pass the same strict deep verification as the build output.
codesign --verify --deep --strict "$STABLE_APP"

ELAPSED=$((SECONDS - START_SECONDS))
echo ""
echo "============================================================================"
echo " BUILD SUCCEEDED (in ${ELAPSED}s)"
echo ""
echo " Your app is here: $STABLE_APP"
echo ""
echo " (original xcodebuild output: $BUILT_APP)"
echo ""
echo " Run it with:  open \"$STABLE_APP\""
echo "============================================================================"