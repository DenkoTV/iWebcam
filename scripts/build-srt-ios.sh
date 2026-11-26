#!/usr/bin/env bash
# Baut libsrt als statische Bibliothek für iOS (arm64, ohne Verschlüsselung)
# nach ios/vendor/srt. Läuft auf macOS mit Xcode (lokal oder in GitHub Actions).
set -euo pipefail

SRT_VERSION="${SRT_VERSION:-v1.5.4}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="$ROOT/ios/vendor/srt"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

git clone --depth 1 --branch "$SRT_VERSION" https://github.com/Haivision/srt.git "$WORK/srt"

cmake -S "$WORK/srt" -B "$WORK/build" \
  -DCMAKE_SYSTEM_NAME=iOS \
  -DCMAKE_OSX_ARCHITECTURES=arm64 \
  -DCMAKE_OSX_DEPLOYMENT_TARGET=16.0 \
  -DCMAKE_BUILD_TYPE=Release \
  -DCMAKE_POLICY_VERSION_MINIMUM=3.5 \
  -DCMAKE_INSTALL_PREFIX="$OUT" \
  -DENABLE_ENCRYPTION=OFF \
  -DENABLE_SHARED=OFF \
  -DENABLE_STATIC=ON \
  -DENABLE_APPS=OFF \
  -DENABLE_UNITTESTS=OFF \
  -DENABLE_BONDING=OFF

cmake --build "$WORK/build" --config Release -j "$(sysctl -n hw.ncpu)"
cmake --install "$WORK/build" --config Release

echo "libsrt $SRT_VERSION installiert nach $OUT"
ls -la "$OUT/lib" "$OUT/include/srt"
