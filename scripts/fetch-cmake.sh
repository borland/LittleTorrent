#!/usr/bin/env bash
set -euo pipefail

# Fetch and extract a pinned CMake release into .cache/.
# Prints the absolute path to the cmake binary on stdout (one line).

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

VERSION="4.5.2"
URL="https://github.com/Kitware/CMake/releases/download/v${VERSION}/cmake-${VERSION}-macos-universal.tar.gz"
EXPECTED_SHA256="55d0cc30ab949dfa074a84cce5b90b45554ed035e032cd6470bc8dae09e86778"

DOWNLOADS="$ROOT/.cache/downloads"
INSTALL_DIR="$ROOT/.cache/cmake/$VERSION"
TARBALL="$DOWNLOADS/cmake-${VERSION}-macos-universal.tar.gz"

# Locate an already-extracted cmake binary, if any.
# `-print -quit` stops at the first match without a pipe, so `pipefail`
# cannot turn a truncated `find` into a SIGPIPE abort.
find_cmake_binary() {
  find "$INSTALL_DIR" -type f -name cmake -perm -u+x -print -quit 2>/dev/null
}

cmake_bin="$(find_cmake_binary || true)"
if [[ -n "$cmake_bin" ]]; then
  echo "$cmake_bin"
  exit 0
fi

mkdir -p "$DOWNLOADS" "$INSTALL_DIR"

# Download (skip if the tarball is already present).
if [[ ! -f "$TARBALL" ]]; then
  echo "Downloading $URL ..." >&2
  tmp="$(mktemp "$DOWNLOADS/cmake-download.XXXXXX")"
  trap 'rm -f "$tmp"' EXIT
  curl -fL --retry 3 -o "$tmp" "$URL"
  mv "$tmp" "$TARBALL"
  trap - EXIT
else
  echo "Tarball already present: $TARBALL" >&2
fi

# Verify checksum.
if command -v sha256sum >/dev/null 2>&1; then
  actual="$(sha256sum "$TARBALL" | awk '{print $1}')"
else
  actual="$(shasum -a 256 "$TARBALL" | awk '{print $1}')"
fi
if [[ "$actual" != "$EXPECTED_SHA256" ]]; then
  echo "ERROR: sha256 mismatch for $TARBALL" >&2
  echo "  expected: $EXPECTED_SHA256" >&2
  echo "  actual:   $actual" >&2
  exit 1
fi
echo "Checksum OK." >&2

# Extract.
echo "Extracting into $INSTALL_DIR ..." >&2
tar -xzf "$TARBALL" -C "$INSTALL_DIR"

cmake_bin="$(find_cmake_binary)"
if [[ -z "$cmake_bin" ]]; then
  echo "ERROR: cmake binary not found under $INSTALL_DIR after extraction" >&2
  exit 1
fi

echo "$cmake_bin"