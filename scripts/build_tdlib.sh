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

# OpenSSL is built from source and linked statically: distribution static libraries
# may depend on extra libraries (e.g. zstd) and tie the binary to one distribution.
OPENSSL_VERSION="3.5.9"
OPENSSL_SHA256="603f5602e2eef00d77fbd429d34dcd5822bb301757a1bc9cdb24c670f1eb859a"
OPENSSL_PREFIX="$PREFIX/openssl"

if [ ! -f "$OPENSSL_PREFIX/lib/libcrypto.a" ]; then
  work="$(dirname "$SRC")/openssl"
  rm -rf "$work" && mkdir -p "$work"
  curl -fsSL -o "$work/openssl.tar.gz" \
    "https://github.com/openssl/openssl/releases/download/openssl-$OPENSSL_VERSION/openssl-$OPENSSL_VERSION.tar.gz"
  echo "$OPENSSL_SHA256  $work/openssl.tar.gz" | sha256sum -c -
  tar -C "$work" -xzf "$work/openssl.tar.gz"
  (
    cd "$work/openssl-$OPENSSL_VERSION"
    ./Configure --prefix="$OPENSSL_PREFIX" --libdir=lib --openssldir=/etc/ssl \
      no-shared no-module no-tests no-docs no-zstd no-brotli no-comp no-legacy -fPIC
    make -j "$JOBS" build_libs
    make install_dev
  )
fi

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
  -DOPENSSL_ROOT_DIR="$OPENSSL_PREFIX" \
  -DOPENSSL_INCLUDE_DIR="$OPENSSL_PREFIX/include" \
  -DOPENSSL_CRYPTO_LIBRARY="$OPENSSL_PREFIX/lib/libcrypto.a" \
  -DOPENSSL_SSL_LIBRARY="$OPENSSL_PREFIX/lib/libssl.a" \
  -DOPENSSL_USE_STATIC_LIBS=TRUE \
  -DZLIB_USE_STATIC_LIBS=ON \
  -DTD_ENABLE_LTO=OFF \
  -DTD_ENABLE_JNI=OFF \
  -DTD_ENABLE_DOTNET=OFF
cmake --build "$SRC/build" --target install -j "$JOBS"

mkdir -p "$PREFIX/share/td"
cp "$SRC/td/generate/scheme/td_api.tl" "$PREFIX/share/td/td_api.tl"
cp "$SRC/LICENSE_1_0.txt" "$PREFIX/share/td/LICENSE_1_0.txt"
echo "$TDLIB_VERSION $TDLIB_COMMIT openssl-$OPENSSL_VERSION" > "$PREFIX/share/td/VERSION"
echo "TDLib $TDLIB_VERSION installed into $PREFIX"
