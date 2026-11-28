#!/usr/bin/env bash
# Builds static TDLib (pinned version) and installs it into a prefix.
#
#   scripts/build_tdlib.sh [PREFIX]
#
# Environment:
#   TDLIB_COMMIT  - commit of github.com/tdlib/td to build (default: pinned below)
#   TDLIB_SRC     - where to clone sources (default: ./_tdlib/src)
#   JOBS          - parallel compile jobs (default: nproc; each needs ~2-4 GB RAM)
set -euo pipefail

TDLIB_VERSION="1.8.71"
TDLIB_COMMIT="${TDLIB_COMMIT:-f10611ee1f03f91ddae8185483a1ccfd3d664668}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PREFIX="${1:-$ROOT/_tdlib/install}"
SRC="${TDLIB_SRC:-$ROOT/_tdlib/src}"
JOBS="${JOBS:-$(nproc)}"

if [ ! -d "$SRC/.git" ]; then
  git init -q "$SRC"
  git -C "$SRC" remote add origin https://github.com/tdlib/td.git
fi
git -C "$SRC" fetch -q --depth 1 origin "$TDLIB_COMMIT"
git -C "$SRC" checkout -q --force FETCH_HEAD

grep -q "VERSION $TDLIB_VERSION" "$SRC/CMakeLists.txt" || {
  echo "commit $TDLIB_COMMIT is not TDLib $TDLIB_VERSION" >&2
  exit 1
}

cmake -S "$SRC" -B "$SRC/build" -G Ninja \
  -DCMAKE_BUILD_TYPE=Release \
  -DCMAKE_INSTALL_PREFIX="$PREFIX" \
  -DCMAKE_POSITION_INDEPENDENT_CODE=ON \
  -DOPENSSL_USE_STATIC_LIBS=TRUE \
  -DZLIB_USE_STATIC_LIBS=ON \
  -DTD_ENABLE_LTO=OFF \
  -DTD_ENABLE_JNI=OFF \
  -DTD_ENABLE_DOTNET=OFF
cmake --build "$SRC/build" --target install -j "$JOBS"

mkdir -p "$PREFIX/share/td"
cp "$SRC/td/generate/scheme/td_api.tl" "$PREFIX/share/td/td_api.tl"
cp "$SRC/LICENSE_1_0.txt" "$PREFIX/share/td/LICENSE_1_0.txt"
echo "$TDLIB_VERSION $TDLIB_COMMIT" > "$PREFIX/share/td/VERSION"
echo "TDLib $TDLIB_VERSION installed into $PREFIX"
