<p align="center">
  <img src="assets/bridge-banner.png" width="720" alt="Bridge" />
</p>

# Bridge

<p align="center">
  <b>Your Android phone, on your Mac or PC, from anywhere</b>
</p>
<p align="center">
  See and control your phone over any network, open its apps in their own windows, and share its files, clipboard, notifications and sign-in codes.
</p>

<div align="center">

  <img src="https://img.shields.io/badge/Status-Working%20Prototype-4F9CF9?style=for-the-badge&labelColor=0A1432" alt="Status" />
  <img src="https://img.shields.io/badge/Stack-Kotlin%20%7C%20Swift%20%7C%20Rust%20%7C%20iroh-4F9CF9?style=for-the-badge&labelColor=0A1432" alt="Stack" />
  <img src="https://img.shields.io/badge/Platforms-Android%2011%2B%20%7C%20macOS%2013%2B%20%7C%20Windows%2010%2B%20%7C%20Linux%20(alpha)-4F9CF9?style=for-the-badge&labelColor=0A1432" alt="Platforms" />

</div>

<br>

## <img src="https://api.iconify.design/lucide/telescope.svg?color=%234F9CF9" width="20" height="20">&nbsp; The Problem
Remote-controlling a phone you own is strangely hard. The tools exist, but each one attempts to solve a single problem.

<table width="100%">
  <tr>
    <td width="33%" valign="top" align="center">
      <br>
      <h3 align="center"><img src="https://api.iconify.design/lucide/cable.svg?color=%234F9CF9" width="18" height="18">&nbsp; Tethering</h3>
      <p align="center">scrcpy is excellent, but it needs a cable or the same Wi-Fi, and a port that changes on every reboot.</p>
      <br>
    </td>
    <td width="33%" valign="top" align="center">
      <br>
      <h3 align="center"><img src="https://api.iconify.design/lucide/lock.svg?color=%234F9CF9" width="18" height="18">&nbsp; Lock Screen</h3>
      <p align="center">Normal screen mirroring apps can't show the lock screen. Android 14+ stops capture the moment the phone locks, so you can't unlock it from afar.</p>
      <br>
    </td>
    <td width="33%" valign="top" align="center">
      <br>
      <h3 align="center"><img src="https://api.iconify.design/lucide/landmark.svg?color=%234F9CF9" width="18" height="18">&nbsp; Banking Apps</h3>
      <p align="center">Banking apps refuse to run while USB debugging is on. "Just leave adb enabled" is not an option on a real phone.</p>
      <br>
    </td>
  </tr>
</table>

<br>

## <img src="https://api.iconify.design/lucide/cpu.svg?color=%234F9CF9" width="20" height="20">&nbsp; The Solution
Bridge treats it as a **connectivity and privilege problem**, rather than a screen-sharing problem. Each phone has a permanent key; the computer dials that key over [iroh](https://iroh.computer) (direct when possible, through an encrypted relay when not). The phone grants itself shell privileges through a one-second wireless-debugging window on localhost, runs scrcpy's capture code, and forwards the streams to a native viewer on the Mac or PC.

### How it works
<p align="center">
  <img src="assets/bridge-architecture.png" width="auto" height="400" alt="Architecture Diagram" />
</p>

1.  **Nearby or Anywhere:** Nearby, the two talk over Bluetooth and the phone uses no internet. Anywhere mode keeps an outbound iroh connection open, so the computer can reach the phone from any network, on cellular and with VPNs on both ends.
2.  **Wake:** The computer sends `START`, over Bluetooth or the tunnel. The phone turns USB debugging on, opens wireless debugging on a random localhost port for about a second, and connects to its own adbd with its own already-trusted key. No pairing code, no computer.
3.  **Daemon:** Over that connection it spawns a shell-uid helper with `app_process`, then closes the window. The helper launches scrcpy's server and relays its video, audio and control sockets. An app opened in its own window gets a virtual display of its own, and stays open through a dropped connection.
4.  **Session:** The Mac plays H.265 (or H.264) with `AVSampleBufferDisplayLayer` and AAC with AudioToolbox; Windows plays H.264 with Media Foundation and WASAPI, Linux with OpenH264. All of them turn mouse and keyboard into scrcpy control messages. The bitrate adapts to the link, and a lost connection picks itself up again.
5.  **Afterwards:** With *Keep ready* on, the helper stays up so the next session starts from anywhere, and a Quick Settings tile pauses it when a banking app complains. With it off, disconnecting turns USB debugging off again.

> Some banking apps look for Developer Options instead of USB Debugging, for which you can disable Developer Options after the setup is complete (At least after using Wifi to connect once and "Keep Ready" on for cellular).

<br>

## <img src="https://api.iconify.design/lucide/shield-check.svg?color=%234F9CF9" width="20" height="20">&nbsp; Security Model

| **When**                  | **What's reachable**                                                                                       |
| :------------------------ | :--------------------------------------------------------------------------------------------------------- |
| **Idle, Keep ready on (default)** | USB debugging stays on, but for the cable only: nothing listens on the network. Bridge itself keeps Bluetooth, and the outbound tunnel in Anywhere mode. Pause it when a banking app complains. |
| **Idle, Keep ready off**  | USB debugging off. Banking apps see a normal phone.                                                        |
| **Bootstrap (~1 s)**      | Wireless debugging on a random port, only on Wi-Fi networks you approved, gated by adbd's key check.       |
| **During a session**      | No ADB listener on any interface. adbd is USB-only; the daemon and proxy bind to loopback.                 |
| **Over the internet**     | Only someone holding the ticket *and* the pairing secret. End-to-end encrypted QUIC; relays forward ciphertext. Bridge's own relay counts how many phones use it each day, by a scrambled form of their key, and keeps no names or addresses. |
| **First start**           | Each app tells Bridge's server once that it was installed: which app it is, its version and the system's. No name, no ID, no address kept. |
| **On the phone itself**   | Other apps can reach the loopback ports, but every connection must open with the pairing secret or is refused. Bridge's app and its helper prove the secret to each other before either says anything, so another app can't pretend to be one of them. |
| **Over Bluetooth**        | The link is verified with an HMAC challenge in both directions before anything is sent. The Mac uses a bonded, link-encrypted channel; Windows and Linux use an unbonded one with AES-GCM on top, keyed from the pairing secret and both handshake nonces. |
| **On the computer**       | Ticket and secret live in the Keychain on the Mac and under DPAPI on Windows, and in the keyring on Linux (or a file only you can read). Another local process that finds the tunnel port has no secret and gets `ERR unauthorized`. |

**Sign-in codes** are off until you turn on *Auth codes* on the phone, which asks once before it takes effect. With it off, nothing code-shaped leaves the phone. With it on, codes travel the same way as notifications, over the verified Bluetooth link or the encrypted tunnel, and a copied code is cleared from the computer's clipboard after a minute if it's still there.

**Apps while the phone is locked** need the PIN, unless you turn on *Open apps while locked* on the phone, which asks once too.

**The pairing secret** is 32 random bytes the phone generates once. The computer learns it over USB (during setup) or as the second word of a copied ticket. "New identity" on the phone rotates it along with the ticket. A phone updated from a build without it needs setting up once more.

<br>

## <img src="https://api.iconify.design/lucide/layers.svg?color=%234F9CF9" width="20" height="20">&nbsp; Tech Stack
Jetpack Compose on the phone, SwiftUI on the Mac, Rust and Slint on Windows and Linux, and two carefully chosen binaries doing the heavy lifting. No networking or protocol libraries: the ADB client, the scrcpy protocol and the video and audio handling are all written here.

| **Component**        | **Technology**                                                                                                | **Description**                                                                            |
| :------------------- | :------------------------------------------------------------------------------------------------------------ | :----------------------------------------------------------------------------------------- |
| **Phone app**        | <img src="https://skillicons.dev/icons?i=kotlin,androidstudio,gradle" valign="middle" />                       | Kotlin and Compose (Material 3 Expressive, Google Sans Flex). Foreground service, in-app ADB client (RSA + TLS), Wi-Fi bootstrap. |
| **Mac app**          | <img src="https://skillicons.dev/icons?i=swift,apple" valign="middle" />                                       | Swift Package: SwiftUI menu bar, AppKit viewer, AVFoundation and AudioToolbox decoding.    |
| **Windows and Linux app** | <img src="https://skillicons.dev/icons?i=rust,windows,linux" valign="middle" />                                      | One Rust crate: Slint UI (Google Sans Flex), WinRT or BlueZ Bluetooth LE, Media Foundation or OpenH264 video, tray icon. Built and started by GitHub Actions. |
| **Connectivity**     | <img src="https://skillicons.dev/icons?i=rust" valign="middle" />                                              | [iroh](https://github.com/n0-computer/iroh) via our build of `dumbpipe`: QUIC, hole punching, and Bridge's own relay with iroh's public ones as backup. |
| **Capture & input**  | <img src="https://raw.githubusercontent.com/Genymobile/scrcpy/refs/heads/master/app/data/scrcpy.png" width="40" valign="middle" /> | [scrcpy](https://github.com/Genymobile/scrcpy)'s server, built from source with a small patch (a muted phone still rings for alarms and calls), run by our shell-uid daemon. |
| **ADB client**       | <img src="https://api.iconify.design/lucide/terminal.svg?color=%234F9CF9" width="36" valign="middle" />        | Adapted from [Shizuku](https://github.com/RikkaApps/Shizuku); talks to the phone's own adbd over loopback. |

<br>

## <img src="https://api.iconify.design/lucide/images.svg?color=%234F9CF9" width="20" height="20">&nbsp; Visuals

| Phone app | Quick Settings tiles | The phone on your Mac |
| :---: | :---: | :---: |
| <img src="assets/screenshot-phone.png" width="100%" /> | <img src="assets/screenshot-tile.png" width="100%" /> | <img src="assets/screenshot-window.png" width="100%" /> |

| Mac panel | One app in its own window |
| :---: | :---: |
| <img src="assets/screenshot-menu.png" width="100%" /> | <img src="assets/screenshot-app.png" width="75%" /> |

| Windows and Linux |
| :---: |
| <img src="assets/screenshot-windows.png" width="100%" /> |

<br>

## <img src="https://api.iconify.design/lucide/rocket.svg?color=%234F9CF9" width="20" height="20">&nbsp; Getting Started

### Install a release

1. **Phone:** download `Bridge-<version>.apk` from [Releases](https://github.com/Bonevane/Bridge/releases) and open it (allow installs from your browser when asked). Requires Android 11+ and an arm64 phone, i.e. anything from the last several years.
2. **Mac (Apple Silicon):** download `Bridge-<version>.dmg`, open it and drag Bridge onto Applications. Everything it needs is inside the bundle. It isn't notarized by Apple, so macOS stops it the first time: open it once, then click **Open Anyway** in System Settings → Privacy & Security.
   **Windows:** download `Bridge-<version>-windows.zip` and unzip it anywhere. Keep the files together. If SmartScreen stops it, click **More info → Run anyway**.

   **Linux (alpha, x86_64):** download `Bridge-<version>-linux-x86_64.zip`, unzip it anywhere and run `Bridge`, keeping the files together. It adds itself to your app menu. Needs BlueZ and, on X11, `libxkbcommon-x11`, which nearly every desktop has. GNOME shows no tray icon without the AppIndicator extension, and only KDE's notifications have a Reply box. **Not yet tested with a real phone:** reports are welcome.
3. **Set up, once:** on the phone, allow the permissions Bridge asks for and turn on Developer options → USB debugging. On the computer, click Bridge's icon (menu bar or tray) → **Set Up Your Phone**, plug the phone in, and accept "Allow USB debugging" with *Always allow*. That's the only time you need the cable. Unplug and click **Mirror Phone.** The first time on each Wi-Fi network Android asks "Allow wireless debugging on this network?"; tick *Always allow*.

macOS will ask for Bluetooth and Notifications the first time; both are needed for the short-range link. On the Mac, Bluetooth pairs the phone in the usual way. Windows and Linux need no Bluetooth pairing at all, and on Windows **don't pair the phone in Windows' Bluetooth settings**: it stops Bridge's link working (Bridge spots it and offers to unpair). A Mac and a PC can both be linked to the phone at the same time.

You can turn Developer options off again after setup. Bridge switches USB debugging itself, but **do it on Wi-Fi**: it also turns USB debugging off, and Bridge can only restart its helper through wireless debugging, which Android offers on Wi-Fi only. Once the helper is back (a few seconds), cellular works again. Do it on LTE and you're stuck until the phone next sees Wi-Fi (or you reconnect via a cable).

### Build from source

```bash
brew install rustup && brew install --cask android-platform-tools
rustup target add aarch64-unknown-linux-musl && pip install ziglang cargo-zigbuild
```

**Phone**
```bash
cd android && ./scripts/build-dumbpipe.sh && ./scripts/build-scrcpy-server.sh
echo "sdk.dir=$HOME/Library/Android/sdk" > local.properties
./gradlew installDebug
```

**Mac**
```bash
cd mac && ./make-app.sh && open build/Bridge.app
```
`make-app.sh` builds and bundles the tunnel, bundles `adb`, and signs ad-hoc; pass `SIGN_ID="<certificate name>"` to sign with a certificate from Keychain Access so macOS keeps the app's permissions between builds. `./release.sh` produces the DMG.

**Windows**
```bash
cd windows && cargo build --release
```
Put `dumbpipe.exe` (from `tunnel/build.sh`) and platform-tools' `adb.exe`, `AdbWinApi.dll` and `AdbWinUsbApi.dll` next to `Bridge.exe`. The [Windows workflow](.github/workflows/windows.yml) does this and uploads the result as an artifact on every push.

**Linux**

The same crate as Windows; `windows/src/linux/` holds what differs (BlueZ Bluetooth, OpenH264 video, D-Bus notifications and tray).

```bash
sudo apt install pkg-config nasm libdbus-1-dev libasound2-dev libfontconfig1-dev libfreetype6-dev libxkbcommon-dev
cd windows && cargo build --release
```

Put `dumbpipe` (from `tunnel/build.sh`) and platform-tools' `adb` next to `Bridge`. The [Linux workflow](.github/workflows/linux.yml) does this, starts the app under a virtual display, and uploads the result on every push.

Then set up the phone as in step 3 above.

### Using it

**Mirroring:** the phone window has buttons beside the picture for Back, Home, Recents, volume, rotate, screenshot, notifications, files and screen off. Shortcuts: ⌘B back · ⌘H home · ⌘R recents · ⌘N notifications · ⌘P power · ⌘O screen off · right-click back (Ctrl instead of ⌘ on Windows and Linux). Drop files on the window to send them to the phone's Download folder. A session ends after an hour, with a warning a minute before, so a forgotten window doesn't use up the relay everyone shares.

**Apps:** opens any of the phone's apps in its own window, two at a time, while the phone itself stays free.

**Files:** browse, sort and search the phone's storage. Broken transfers carry on where they stopped.

**Auth Codes:** turn on *Auth codes* in Bridge on the phone. Codes from texts and email then arrive with a **Copy** button and wait here for ten minutes, named after whoever sent them. Your Google Authenticator codes are here too, even while the phone is locked in your pocket (Keep ready, or a session, keeps the helper running).

<br>

## <img src="https://api.iconify.design/lucide/map.svg?color=%234F9CF9" width="20" height="20">&nbsp; Roadmap
- [x] **Tunnel:** iroh connection with a permanent identity; works on cellular and through VPNs
- [x] **Remote wake:** phone turns USB debugging on and starts its own privileged daemon on request
- [x] **Reboot without cable:** Wi-Fi bootstrap via mDNS + TLS, no pairing
- [x] **adb-free sessions:** native viewer, no ADB port on the network while mirroring
- [x] **Audio:** AAC stream, optional mute of the phone's own speaker
- [x] **Adaptive bitrate:** steps down on a slow link, back up when it clears
- [x] **Banking mode:** a Quick Settings tile pauses USB debugging, or turn Keep ready off to end it with every session
- [x] **Self-update:** new builds installed through the tunnel, no cable
- [x] **Clipboard sync** both ways, during a session or in the background
- [x] **File drop:** drag files onto the phone window
- [x] **Notification mirroring:** works even with USB debugging off
- [x] **Bluetooth link:** notifications and clipboard travel over BLE when the phone is nearby, so no tunnel has to stay open
- [x] **Native interfaces:** Material 3 Expressive on the phone, a glass panel in the menu bar on the Mac and in the tray on Windows and Linux
- [x] **Windows client:** the same features in Rust; a Mac and a PC can be linked at once
- [x] **Notification icons:** the phone's app icons on Mac and Windows notifications
- [x] **Reply from notifications** on the computer, and clearing a notification on one side clears it on the other
- [x] **Now Playing:** what the phone is playing, with its cover, a seek bar and controls, on the computer
- [x] **Phone status:** battery, network and mode at a glance
- [x] **Phone files:** browse the phone's storage and download from it, no mirroring needed; sort, search a folder or the whole phone; transfers show progress
- [x] **Health and updates:** problems on the phone show on every app before they break anything, and all three apps update themselves, checked against published checksums
- [x] **Easy on the battery:** computers let go of the phone while they sleep, and Off can stop everything Bridge left running
- [x] **Full notifications:** long messages come through whole, not just their first line
- [x] **Sign-in codes:** codes from texts and email with a Copy button, and Google Authenticator's codes read from the locked phone
- [x] **Apps in their own window:** two at a time, without taking over the phone
- [x] **Images on the clipboard and Share to Bridge** from the phone
- [x] **Bridge's own relay:** connects faster than the public ones, which stay as backup
- [ ] **Linux client:** built from the Windows code, in alpha until it's been tested with a real phone
- [ ] **Desktop mode:** Android's desktop in a window on the computer
- [ ] **Internet notifications and clipboard on Windows and Linux** (the Mac has them)
- [ ] **Auto-pause** when a listed app comes to the foreground
- [ ] **More authenticator apps** (2FAS, Ente Auth, Proton Pass, Bitwarden Authenticator, Microsoft Authenticator)
- [ ] **Files over Bluetooth** as well as the tunnel
- [ ] **Device pairing:** approve new computers on the phone instead of a bearer ticket
- [ ] **iroh in-app:** replace the dumbpipe binary with the library

<br>

## <img src="https://api.iconify.design/lucide/heart-handshake.svg?color=%234F9CF9" width="20" height="20">&nbsp; Acknowledgements
- [scrcpy](https://github.com/Genymobile/scrcpy): the server does the real work on the phone
- [iroh](https://github.com/n0-computer/iroh) and [dumbpipe](https://github.com/n0-computer/dumbpipe): connectivity that just works
- [Shizuku](https://github.com/RikkaApps/Shizuku): the in-app ADB client is adapted from theirs
- [Google Sans Flex](https://github.com/googlefonts/googlesans-flex): the typeface on the phone, Windows and Linux, under the SIL Open Font License
- [thedjchi's Shizuku fork](https://github.com/thedjchi/Shizuku/wiki): for the TCP-mode-and-intents trick that unlocked the banking-app problem
- [awesome-readme](https://github.com/matiassingers/awesome-readme#readme): for listing this README among its examples [![Awesome](https://cdn.jsdelivr.net/gh/sindresorhus/awesome@d7305f38d29fed78fa85652e3a63e154dd8e8829/media/badge.svg)](https://github.com/matiassingers/awesome-readme#readme)

Bridge is released under the [Apache License 2.0](LICENSE). See `NOTICE` for the licences of the parts it builds on.

<br>

<div align="center">

[![GitHub](https://img.shields.io/badge/GitHub-181717?style=flat&logo=github&logoColor=white)](https://github.com/bonevane)
[![Portfolio](https://img.shields.io/badge/Portfolio-4285F4?style=flat&logo=googlechrome&logoColor=white)](https://bonevane.dev)
[![Email](https://img.shields.io/badge/Email-34A853?style=flat&logo=gmail&logoColor=white)](mailto:rahmad.atomic44@gmail.com)

</div>

<p align="center">
  <sub>Made with &nbsp;<sub><img src="https://api.iconify.design/lucide/heart.svg?color=%234F9CF9" width="14" height="14"></sub>&nbsp; by Bonevane</sub>
</p>
