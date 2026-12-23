#!/usr/bin/env bash
# Builds Bridge's tunnel: dumbpipe 0.39.0 (n0-computer, MIT/Apache-2.0) with two
# small patches that make it use Bridge's own relay (../relay).
#   dumbpipe.patch  relays.rs: ours first, iroh's public relays as backup
#   iroh.patch      keep our relay as the home relay while it is in use
#
#   tunnel/build.sh                                  for this computer -> out/dumbpipe
#   tunnel/build.sh aarch64-unknown-linux-musl       for the phone     -> out/libdumbpipe.so
# The phone's needs `pip install ziglang cargo-zigbuild` (a C cross-compiler).
set -euo pipefail
cd "$(dirname "$0")"
TARGET="${1:-}"
WORK="$PWD/.build"

fetch() {  # url, sha256, folder
    local file="$WORK/$3.tar.gz"
    curl -fsSL "$1" -o "$file"
    local got; got=$( (sha256sum "$file" 2>/dev/null || shasum -a 256 "$file") | cut -d' ' -f1)
    [ "$got" = "$2" ] || { echo "$1 isn't the file we expect" >&2; exit 1; }
    rm -rf "${WORK:?}/$3" && mkdir "$WORK/$3"
    tar -xzf "$file" --strip-components 1 -C "$WORK/$3"
}
mkdir -p "$WORK" out
fetch https://github.com/n0-computer/dumbpipe/archive/refs/tags/v0.39.0.tar.gz \
    89d01b0b6d25fc8baf06ab791fd0a2b35b24ac51d0bd01b64d36c35750aaf3e9 dumbpipe
fetch https://static.crates.io/crates/iroh/iroh-1.0.0.crate \
    6435544bb3a5c4e6ff7affaa0c0aa0d1bca45bd700226329d5059d3eb54f9dff iroh
patch -d "$WORK/dumbpipe" -p1 -s < dumbpipe.patch
patch -d "$WORK/iroh" -p1 -s < iroh.patch

export CARGO_TARGET_DIR="$WORK/target"
cd "$WORK/dumbpipe"
if [ -z "$TARGET" ]; then
    cargo build --release
    cp "$CARGO_TARGET_DIR"/release/dumbpipe* ../../out/ 2>/dev/null || true
    rm -f ../../out/*.d ../../out/*.pdb
else
    cargo zigbuild --release --target "$TARGET"
    cp "$CARGO_TARGET_DIR/$TARGET/release/dumbpipe" ../../out/libdumbpipe.so
fi
ls -l ../../out
