#!/usr/bin/env bash
# Builds scrcpy's server (Apache-2.0, https://github.com/Genymobile/scrcpy),
# the part that captures the screen and sound and injects input on the phone.
# With changes of ours (scrcpy-server.patch): with "Mute the phone" on, alarms,
# calls and notification sounds stay on the phone; the bit rate can change while
# the video runs; an app's own screen draws straight into the video (ScreenDoor.kt).
#
# It is a dex jar, but we ship it under a .so name so Android extracts it to
# disk at install time (same trick as dumbpipe) where the shell-uid daemon can
# load it with `CLASSPATH=... app_process`.
#
# Needs a JDK, and the Android SDK's platform 36 and build tools 36.0.0.
set -euo pipefail

VERSION=5.2        # with SCRCPY_VERSION in Daemon.kt; check AppInput.lengthOf too
COMMIT=ac19d5fc07d4fa6c14afd90c9f882952f7a5b59b
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
DEST="$ROOT/app/src/main/jniLibs/arm64-v8a"

# The SDK and Java as Gradle finds them, unless they're set already.
export ANDROID_HOME="${ANDROID_HOME:-$(sed -n 's/^sdk.dir=//p' "$ROOT/local.properties")}"
if [ -z "${JAVA_HOME:-}" ] && [ -f ~/.gradle/gradle.properties ]; then
    JAVA_HOME="$(sed -n 's/^org.gradle.java.home=//p' ~/.gradle/gradle.properties)"
fi
[ -n "${JAVA_HOME:-}" ] && export JAVA_HOME PATH="$JAVA_HOME/bin:$PATH"

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
git -C "$WORK" init -q
git -C "$WORK" fetch -q --depth 1 https://github.com/Genymobile/scrcpy "$COMMIT"
git -C "$WORK" checkout -q FETCH_HEAD
git -C "$WORK" apply "$HERE/scrcpy-server.patch"
grep -q "SCRCPY_VERSION_NAME=$VERSION$" "$WORK/server/build_without_gradle.sh" || { echo "That commit isn't version $VERSION" >&2; exit 1; }
mkdir -p "$WORK/out" "$DEST"
(cd "$WORK/server" && ANDROID_PLATFORM=36 ANDROID_BUILD_TOOLS=36.0.0 BUILD_DIR="$WORK/out" ./build_without_gradle.sh)
cp "$WORK/out/scrcpy-server" "$DEST/libscrcpy.so"
echo "Done: $DEST/libscrcpy.so"
