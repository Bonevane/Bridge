# Architecture

[← Back to the README](../README.md)

<p align="center">
  <img src="../assets/bridge-architecture.png" width="100%" alt="How the computer and the phone are connected" />
</p>

Each phone has a permanent key. The computer dials that key over [iroh](https://iroh.computer): directly when possible, through an encrypted relay when not.

On the phone, Bridge gives itself shell privileges, runs scrcpy's capture code and sends the streams to a native viewer on the computer.

**Why not just use scrcpy?** It needs a cable or the same Wi-Fi, and USB debugging left on, which many banking apps refuse. Ordinary mirroring apps can't show the lock screen, because Android stops them when the phone locks.

## <img src="https://api.iconify.design/material-symbols/cast-rounded.svg?color=%234F9CF9" width="24" height="24" valign="middle">&nbsp; Session

1. **Wake.** The computer sends `START` over Bluetooth or the tunnel. The phone turns USB debugging on, opens wireless debugging for about a second, and connects to its own adbd with a key it already trusts.
2. **Helper.** Over that connection, Bridge starts a helper with `app_process` that runs as the shell user, then turns wireless debugging off. The helper starts scrcpy's server and passes on its video, audio and control streams.
3. **Picture and input.** The computer decodes the video and sends mouse and keyboard back as scrcpy control messages. The bitrate follows the connection without restarting the video, and a lost connection is picked up again.
4. **End.** With *Keep ready* on, the helper stays up for the next session. With it off, USB debugging is turned off.

**App windows:** each app gets its own virtual display that draws straight into the video encoder. It works with the phone's screen off and stays open through a dropped connection.

| | Video | Sound |
| :--- | :--- | :--- |
| **Mac** | H.265 or H.264, AVFoundation | AudioToolbox |
| **Windows** | H.265 or H.264, Media Foundation | WASAPI |
| **Linux** | H.264, OpenH264 | ALSA |

## <img src="https://api.iconify.design/material-symbols/category-rounded.svg?color=%234F9CF9" width="24" height="24" valign="middle">&nbsp; Tech stack

Jetpack Compose on the phone, SwiftUI on the Mac, Rust and Slint on Windows and Linux, and two bundled binaries (dumbpipe and scrcpy's server). No other networking or protocol libraries: the ADB client, the scrcpy protocol and the video and audio handling are all written here.

| **Component**        | **Technology**                                                                                                | **Description**                                                                            |
| :------------------- | :------------------------------------------------------------------------------------------------------------ | :----------------------------------------------------------------------------------------- |
| **Phone app**        | <img src="https://skillicons.dev/icons?i=kotlin,androidstudio,gradle" valign="middle" />                       | Kotlin and Compose (Material 3 Expressive, Google Sans Flex). Foreground service, in-app ADB client (RSA + TLS), Wi-Fi bootstrap. |
| **Mac app**          | <img src="https://skillicons.dev/icons?i=swift,apple" valign="middle" />                                       | Swift Package: SwiftUI menu bar, AppKit viewer, AVFoundation and AudioToolbox decoding.    |
| **Windows and Linux app** | <img src="https://skillicons.dev/icons?i=rust,windows,linux" valign="middle" />                                      | One Rust crate: Slint UI (Google Sans Flex), WinRT or BlueZ Bluetooth LE, Media Foundation or OpenH264 video, tray icon. Built and started by GitHub Actions. |
| **Connectivity**     | <img src="https://skillicons.dev/icons?i=rust" valign="middle" />                                              | [iroh](https://github.com/n0-computer/iroh) via our build of `dumbpipe`: QUIC, hole punching, and Bridge's own relay with iroh's public ones as backup. |
| **Capture & input**  | <img src="https://raw.githubusercontent.com/Genymobile/scrcpy/refs/heads/master/app/data/scrcpy.png" width="40" valign="middle" /> | [scrcpy](https://github.com/Genymobile/scrcpy)'s server, built from source with a [patch](../android/scripts/scrcpy-server.patch) (a muted phone still rings for alarms and calls, the bitrate changes live, app windows need no mirror), run by our shell-uid daemon. |
| **ADB client**       | <img src="https://api.iconify.design/material-symbols/terminal-rounded.svg?color=%234F9CF9" width="40" valign="middle" />        | Adapted from [Shizuku](https://github.com/RikkaApps/Shizuku); talks to the phone's own adbd over loopback. |
