#!/usr/bin/env bash
set -euo pipefail

# Fetch and extract a pinned XcodeGen release into .cache/.
# Prints the absolute path to the xcodegen binary on stdout (one line).

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

VERSION="2.49.1"
URL="https://github.com/yonaskolb/XcodeGen/releases/download/${VERSION}/xcodegen.zip"

# Provenance: TRUST-ON-FIRST-USE PINNING.
#
# The XcodeGen release publishes no checksum, and we deliberately did not go
# hunting for an "authoritative" one from other sources. The values below were
# computed from the archive this script downloaded on its FIRST run, so that
# first download was NOT independently verified — it is trusted because it came
# from the pinned release tag over HTTPS.
#
# What this does buy us: every run AFTER the first verifies the archive against
# these constants and fails loudly on any drift, so a swapped-out or corrupted
# archive cannot silently propagate. It is not a proof of authenticity.
EXPECTED_SHA256="85a9fc411a8d0c1679093b9cd56f6cc4d6b360758eb8a0819cc730e10730f63b"
EXPECTED_SIZE=5801222

DOWNLOADS="$ROOT/.cache/downloads"
INSTALL_DIR="$ROOT/.cache/xcodegen"
ZIPBALL="$DOWNLOADS/xcodegen.zip"

# Locate an already-extracted xcodegen binary, if any.
# `-print -quit` stops at the first match without a pipe, so `pipefail`
# cannot turn a truncated `find` into a SIGPIPE abort.
find_xcodegen_binary() {
  find "$INSTALL_DIR" -type f -name xcodegen -perm -u+x -print -quit 2>/dev/null
}

xcodegen_bin="$(find_xcodegen_binary || true)"
if [[ -n "$xcodegen_bin" ]]; then
  echo "$xcodegen_bin"
  exit 0
fi

mkdir -p "$DOWNLOADS" "$INSTALL_DIR"

# Download (skip if the archive is already present).
if [[ ! -f "$ZIPBALL" ]]; then
  echo "Downloading $URL ..." >&2
  tmp="$(mktemp "$DOWNLOADS/xcodegen-download.XXXXXX")"
  trap 'rm -f "$tmp"' EXIT
  curl -fL --retry 3 -o "$tmp" "$URL"
  mv "$tmp" "$ZIPBALL"
  trap - EXIT
else
  echo "Archive already present: $ZIPBALL" >&2
fi

# Verify size.
size="$(wc -c < "$ZIPBALL" | tr -d '[:space:]')"
if [[ "$size" != "$EXPECTED_SIZE" ]]; then
  echo "ERROR: unexpected archive size for $ZIPBALL" >&2
  echo "  expected: $EXPECTED_SIZE" >&2
  echo "  actual:   $size" >&2
  exit 1
fi

# Verify checksum.
if command -v sha256sum >/dev/null 2>&1; then
  actual="$(sha256sum "$ZIPBALL" | awk '{print $1}')"
else
  actual="$(shasum -a 256 "$ZIPBALL" | awk '{print $1}')"
fi
if [[ "$actual" != "$EXPECTED_SHA256" ]]; then
  echo "ERROR: sha256 mismatch for $ZIPBALL" >&2
  echo "  expected: $EXPECTED_SHA256" >&2
  echo "  actual:   $actual" >&2
  exit 1
fi
echo "Checksum OK." >&2

# Extract into the dedicated install dir. Nothing in here is ever executed
# from within the extraction directory; callers invoke the binary by absolute
# path.
echo "Extracting into $INSTALL_DIR ..." >&2
unzip -q -o "$ZIPBALL" -d "$INSTALL_DIR"

xcodegen_bin="$(find_xcodegen_binary)"
if [[ -z "$xcodegen_bin" ]]; then
  echo "ERROR: xcodegen binary not found under $INSTALL_DIR after extraction" >&2
  exit 1
fi

echo "$xcodegen_bin"