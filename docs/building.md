# Building from source

[← Back to the README](../README.md)

The tools first (on a Mac):

```bash
brew install rustup && brew install --cask android-platform-tools
rustup target add aarch64-unknown-linux-musl && pip install ziglang cargo-zigbuild
```

## <img src="https://api.iconify.design/material-symbols/mobile-rounded.svg?color=%234F9CF9" width="24" height="24" valign="middle">&nbsp; Phone

```bash
cd android && ./scripts/build-dumbpipe.sh && ./scripts/build-scrcpy-server.sh
echo "sdk.dir=$HOME/Library/Android/sdk" > local.properties
./gradlew installDebug
```

## <img src="https://api.iconify.design/material-symbols/laptop-mac-rounded.svg?color=%234F9CF9" width="24" height="24" valign="middle">&nbsp; Mac

```bash
cd mac && ./make-app.sh && open build/Bridge.app
```

`make-app.sh` builds and bundles the tunnel, bundles `adb`, and signs ad-hoc; pass `SIGN_ID="<certificate name>"` to sign with a certificate from Keychain Access so macOS keeps the app's permissions between builds. `./release.sh` produces the DMG.

## <img src="https://api.iconify.design/material-symbols/grid-view-rounded.svg?color=%234F9CF9" width="24" height="24" valign="middle">&nbsp; Windows

```bash
cd windows && cargo build --release
```

Put `dumbpipe.exe` (from `tunnel/build.sh`) and platform-tools' `adb.exe`, `AdbWinApi.dll` and `AdbWinUsbApi.dll` next to `Bridge.exe`. The [Windows workflow](../.github/workflows/windows.yml) does this and uploads the result as an artifact on every push.

## <img src="https://api.iconify.design/material-symbols/terminal-rounded.svg?color=%234F9CF9" width="24" height="24" valign="middle">&nbsp; Linux

The same crate as Windows; `windows/src/linux/` holds what differs (BlueZ Bluetooth, OpenH264 video, D-Bus notifications and tray).

```bash
sudo apt install pkg-config nasm libdbus-1-dev libasound2-dev libfontconfig1-dev libfreetype6-dev libxkbcommon-dev
cd windows && cargo build --release
```

Put `dumbpipe` (from `tunnel/build.sh`) and platform-tools' `adb` next to `Bridge`. The [Linux workflow](../.github/workflows/linux.yml) does this, starts the app under a virtual display, and uploads the result on every push.

Then set the phone up as usual: open Bridge on both and follow it.
