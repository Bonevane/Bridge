#!/usr/bin/env bash
# Builds the phone's tunnel (see ../../tunnel) and places it where the Android
# build packages it as a native library. Needs Rust, and once:
#   rustup target add aarch64-unknown-linux-musl
#   pip install ziglang cargo-zigbuild
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
DEST="$ROOT/android/app/src/main/jniLibs/arm64-v8a"
"$ROOT/tunnel/build.sh" aarch64-unknown-linux-musl
mkdir -p "$DEST"
cp "$ROOT/tunnel/out/libdumbpipe.so" "$DEST/libdumbpipe.so"
chmod 755 "$DEST/libdumbpipe.so"
echo "Done: $DEST/libdumbpipe.so"
