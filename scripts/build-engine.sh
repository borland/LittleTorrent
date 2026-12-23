#!/usr/bin/env bash
set -euo pipefail

# Configure and build the libtorrent-rasterbar static library into
# build/libtorrent/, producing build/libtorrent/libtorrent-rasterbar.a.
#
# Safe to invoke from any working directory and safe to re-run: the repo root
# is resolved from this script's own location, every path handed to CMake is
# absolute, and CMake's own incremental build makes repeat runs cheap.
#
# Prerequisites (run these first):
#   ./scripts/fetch-cmake.sh      (fetched automatically below)
#   ./scripts/vendor-boost.sh     (Boost headers under vendor/boost/)
#   libtorrent's try_signal submodule, checked out at vendor/libtorrent

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

# try_signal is a libtorrent submodule. If it is missing, CMake configuration
# succeeds but the build fails deep in compilation, which is a confusing way to
# learn about it. Check up front instead. This script deliberately does NOT
# run the submodule command itself — a build script must not mutate git state.
if [[ ! -f "$ROOT/vendor/libtorrent/deps/try_signal/try_signal.cpp" ]]; then
  echo "ERROR: libtorrent's try_signal submodule is not checked out." >&2
  echo "  missing: $ROOT/vendor/libtorrent/deps/try_signal/try_signal.cpp" >&2
  echo "  Run:" >&2
  echo "    git -C vendor/libtorrent submodule update --init deps/try_signal" >&2
  exit 1
fi

CM="$("$ROOT/scripts/fetch-cmake.sh")"

echo "Configuring libtorrent with $CM ..." >&2

# -DCMAKE_DISABLE_FIND_PACKAGE_OpenSSL=ON is load-bearing: it forces libtorrent
# onto its built-in crypto path (CommonCrypto on Apple platforms) and stops
# CMake from finding a Homebrew OpenSSL, which would make the build depend on
# something outside the repo. Do not remove it.
# -DCMAKE_OSX_DEPLOYMENT_TARGET is a user decision ("target macOS 27 or above"),
# and it MUST stay in agreement with `deploymentTarget` in app/project.yml.
# Leaving it empty makes CMake tag these objects with the host SDK version
# (27.3) while the app target links as an older version, which the linker
# reports as:
#   ld: warning: object file (...libtorrent-rasterbar.a[...]) was built for
#   newer 'macOS' version (27.3) than being linked (27.2)
env -u BOOST_ROOT "$CM" \
  -S "$ROOT/vendor/libtorrent" \
  -B "$ROOT/build/libtorrent" \
  -G "Unix Makefiles" \
  -DCMAKE_BUILD_TYPE=Release \
  -DCMAKE_OSX_ARCHITECTURES=arm64 \
  -DCMAKE_OSX_DEPLOYMENT_TARGET=27.0 \
  -DBUILD_SHARED_LIBS=OFF \
  -Dencryption=ON \
  -Ddht=ON \
  -Dwebtorrent=OFF \
  -Dbuild_tests=OFF \
  -Dbuild_examples=OFF \
  -Dbuild_tools=OFF \
  -Dpython-bindings=OFF \
  -DBoost_INCLUDE_DIR="$ROOT/vendor/boost" \
  -DBoost_NO_SYSTEM_PATHS=ON \
  -DCMAKE_DISABLE_FIND_PACKAGE_OpenSSL=ON

echo "Building libtorrent ..." >&2

"$CM" --build "$ROOT/build/libtorrent" --parallel "$(sysctl -n hw.ncpu)"

echo "libtorrent built at $ROOT/build/libtorrent/libtorrent-rasterbar.a" >&2