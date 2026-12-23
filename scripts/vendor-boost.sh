#!/usr/bin/env bash
set -euo pipefail

# Vendor the Boost header tree (headers only — no Boost libraries are built
# or linked) into vendor/boost/ from a pinned official release.
# The include dir is <repo>/vendor/boost, so `#include <boost/asio.hpp>` resolves.

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

VERSION="1.93.0"
URL="https://archives.boost.io/release/${VERSION}/source/boost_1_93_0.tar.bz2"
EXPECTED_SHA256="f398a9271c363c7a6bb51f57734db9226dd8a89be2bad6792ba906c9e5b0febb"
EXPECTED_SIZE=234106379

DOWNLOADS="$ROOT/.cache/downloads"
BOOST_DIR="$ROOT/vendor/boost"
TARBALL="$DOWNLOADS/boost_1_93_0.tar.bz2"
SENTINEL="$BOOST_DIR/boost/version.hpp"

mkdir -p "$DOWNLOADS" "$BOOST_DIR"

# `vendor/boost/` is listed in the repo's committed .gitignore. This script
# deliberately does NOT modify .gitignore itself — a dependency-fetch script
# should not mutate tracked files (it would create unexpected diffs when the
# pipeline is re-run from clean).

# Skip the download if the tarball is already present.
if [[ ! -f "$TARBALL" ]]; then
  echo "Downloading $URL ..." >&2
  tmp="$(mktemp "$DOWNLOADS/boost-download.XXXXXX")"
  trap 'rm -f "$tmp"' EXIT
  curl -fL --retry 3 -o "$tmp" "$URL"
  mv "$tmp" "$TARBALL"
  trap - EXIT
else
  echo "Tarball already present: $TARBALL" >&2
fi

size="$(wc -c < "$TARBALL" | tr -d '[:space:]')"
if [[ "$size" != "$EXPECTED_SIZE" ]]; then
  echo "ERROR: unexpected tarball size for $TARBALL" >&2
  echo "  expected: $EXPECTED_SIZE" >&2
  echo "  actual:   $size" >&2
  exit 1
fi

# Skip checksum + extraction if the headers are already in place.
if [[ -f "$SENTINEL" ]]; then
  echo "Boost headers already vendored: $SENTINEL" >&2
  exit 0
fi

# Verify checksum.
# Provenance: confirmed against Boost's published metadata at
# https://archives.boost.io/release/1.93.0/source/boost_1_93_0.tar.bz2.json
# (verified 2026-12-24; Boost publishes no .sha256 sidecar file).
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

# Extract only the header subtree. --strip-components=1 drops the
# boost_1_93_0/ prefix so headers land at vendor/boost/boost/...
echo "Extracting headers into $BOOST_DIR ..." >&2
tar -xjf "$TARBALL" -C "$BOOST_DIR" --strip-components=1 boost_1_93_0/boost

if [[ ! -f "$SENTINEL" ]]; then
  echo "ERROR: $SENTINEL not found after extraction" >&2
  exit 1
fi
echo "Boost headers vendored at $BOOST_DIR" >&2