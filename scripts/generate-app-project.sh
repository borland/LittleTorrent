#!/usr/bin/env bash
set -euo pipefail

# Generate app/LittleTorrent.xcodeproj from app/project.yml using the pinned
# XcodeGen fetched by scripts/fetch-xcodegen.sh.
#
# Safe to invoke from any working directory: the repo root is resolved from
# this script's own location, and every path handed to xcodegen is absolute.

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

XCGENCODE="$("$ROOT/scripts/fetch-xcodegen.sh")"

echo "Generating project with $XCGENCODE ..." >&2

"$XCGENCODE" generate \
  --spec "$ROOT/app/project.yml" \
  --project "$ROOT/app" \
  --project-root "$ROOT"

echo "Project generated at $ROOT/app/LittleTorrent.xcodeproj" >&2