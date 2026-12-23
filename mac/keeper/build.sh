#!/usr/bin/env bash
# Builds and signs bridge-keychain. Only needed if keeper.c really has to
# change: every new build makes macOS ask each user for their password once.
set -euo pipefail
cd "$(dirname "$0")"
clang -Os -Wall -arch arm64 -arch x86_64 -mmacosx-version-min=13.0 \
    -framework Security -framework CoreFoundation keeper.c -o bridge-keychain
codesign --force --options runtime --identifier com.bonevane.bridge.keychain --sign "${SIGN_ID:-Bridge Dev}" bridge-keychain
codesign -dvv bridge-keychain 2>&1 | grep -E "Identifier|Authority|flags"
