#!/usr/bin/env bash
set -euo pipefail

# Headless selftest harness (piece 2c). Runs the built app in selftest mode:
#
#   ./scripts/run-selftest.sh <scenario>
#
# The app is launched with LT_SELFTEST=<scenario> in its environment; the app
# (app/Sources/SelfTest.swift) runs the named scenario, prints
# "SELFTEST[<scenario>]: PASS <check>" / "FAIL <check>" lines to stdout, and
# exits 0 (all checks passed) or 1 (any check failed / unknown scenario).
#
# This script exits 0 ONLY if BOTH:
#   - the app exited 0, AND
#   - the captured output contains a positive "SELFTEST[<scenario>]: PASS" line.
# A scenario that silently no-ops prints no PASS line and therefore cannot pass
# — the positive proof is required, absence of failure is not.
#
# Builds are assumed done (a fresh Debug build of LittleTorrent.app must exist);
# this script does not build. A 20 s watchdog kills the app if it hangs, so a
# stuck scenario becomes a failure rather than a stuck session.
#
# Safe to invoke from any working directory: the repo root is resolved from
# this script's own location and every path is absolute.

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

# Test fixtures live in the repo, NOT in the app bundle (the bundle is a
# build artifact). Scenarios that need a fixture read this env var (piece
# 2e's `addremove` uses test/fixtures/test1.torrent).
export LT_FIXTURE_DIR="$ROOT/test/fixtures"

WATCHDOG_SECONDS=20

if [[ $# -lt 1 ]]; then
  echo "usage: $0 <scenario>" >&2
  exit 2
fi
SCENARIO="$1"

APP="$ROOT/build/DerivedData/Build/Products/Debug/LittleTorrent.app/Contents/MacOS/LittleTorrent"

# NOTE: this is the ~40 KB stub executable. Debug builds split the image
# (LittleTorrent.debug.dylib holds the real code), but *running* the stub is
# correct — the dylib note only applies to nm/otool/codesign checks.
if [[ ! -x "$APP" ]]; then
  echo "ERROR: app not found or not executable: $APP" >&2
  echo "  Build first (xcodebuild -project app/LittleTorrent.xcodeproj -scheme LittleTorrent ...)." >&2
  exit 1
fi

OUT="$(mktemp "${TMPDIR:-/tmp}/lt-selftest-out.XXXXXX")"
trap 'rm -f "$OUT"' EXIT

echo "run-selftest: scenario '$SCENARIO' — running $APP" >&2

LT_SELFTEST="$SCENARIO" "$APP" >"$OUT" 2>&1 &
app_pid=$!

# Watchdog: after WATCHDOG_SECONDS, escalate SIGTERM then SIGKILL. Signals
# delivered to an already-exited (zombie) child are harmless no-ops; `wait`
# below still reaps the real exit status.
(
  sleep "$WATCHDOG_SECONDS"
  if kill -0 "$app_pid" 2>/dev/null; then
    echo "run-selftest: watchdog: app still running after ${WATCHDOG_SECONDS}s — sending SIGTERM" >&2
    kill "$app_pid" 2>/dev/null || true
    sleep 2
    if kill -0 "$app_pid" 2>/dev/null; then
      echo "run-selftest: watchdog: app still running after SIGTERM — sending SIGKILL" >&2
      kill -9 "$app_pid" 2>/dev/null || true
    fi
  fi
) &
watchdog_pid=$!

app_status=0
wait "$app_pid" || app_status=$?

kill "$watchdog_pid" 2>/dev/null || true
wait "$watchdog_pid" 2>/dev/null || true

# Surface the app's captured stdout+stderr on this script's stdout so callers
# (and the Done-criteria greps) see the PASS/FAIL lines verbatim.
cat "$OUT"

if [[ "$app_status" -ne 0 ]]; then
  echo "run-selftest: FAIL — app exited with status $app_status" >&2
  exit 1
fi

if ! grep -Fq -- "SELFTEST[$SCENARIO]: PASS" "$OUT"; then
  echo "run-selftest: FAIL — app exited 0 but no positive 'SELFTEST[$SCENARIO]: PASS' line was printed" >&2
  exit 1
fi

echo "run-selftest: PASS — scenario '$SCENARIO'" >&2
exit 0