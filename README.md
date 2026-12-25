<p align="center">
  <img src="assets/bridge-banner.png" width="100%" alt="Bridge" />
</p>

<p align="center">
  Bridge lets you see and control an Android phone from a Mac, Windows or Linux computer, over any network.<br>
  It also shares files, clipboard, notifications and sign-in codes between them.
</p>

<p align="center">
  <a href="https://github.com/Bonevane/Bridge/releases/latest"><img src="assets/get-android.png" height="38" alt="Download for Android 11 or newer" /></a>&nbsp;
  <a href="https://github.com/Bonevane/Bridge/releases/latest"><img src="assets/get-mac.png" height="38" alt="Download for Mac, M1 or newer" /></a>&nbsp;
  <a href="https://github.com/Bonevane/Bridge/releases/latest"><img src="assets/get-windows.png" height="38" alt="Download for Windows 10 or newer" /></a>&nbsp;
  <a href="https://github.com/Bonevane/Bridge/releases/latest"><img src="assets/get-linux.png" height="38" alt="Download for Linux, alpha" /></a>
</p>

<br>

## <img src="https://api.iconify.design/material-symbols/photo-library-rounded.svg?color=%234F9CF9" width="24" height="24" valign="middle">&nbsp; Screenshots

<div align="center">

| Mirroring on a Mac | An app in its own window | Mac menu |
| :---: | :---: | :---: |
| <img src="assets/screenshot-window.png" height="400" alt="The phone's screen on a Mac" /> | <img src="assets/screenshot-app.png" height="400" alt="The phone's Calculator in its own window" /> | <img src="assets/screenshot-menu.png" height="400" alt="Bridge's menu on a Mac" /> |

</div>

<div align="center">

| Windows and Linux panel | Windows and Linux window |
| :---: | :---: |
| <img src="assets/screenshot-pc-panel.png" height="330" alt="Bridge's panel, opened from the tray" /> | <img src="assets/screenshot-pc-codes.png" height="330" alt="The window with Apps, Files and Auth Codes" /> |

</div>

<br>

## <img src="https://api.iconify.design/material-symbols/category-rounded.svg?color=%234F9CF9" width="24" height="24" valign="middle">&nbsp; Features

<p align="center">
  <img src="assets/bridge-features.png" width="100%" alt="Mirroring, apps, files, notifications, clipboard, auth codes and media" />
</p>

- **Mirroring:** view and control the screen with sound, including the lock screen.
- **Apps:** open up to two phone apps in separate windows.
- **Files:** browse, search and transfer files in both directions.
- **Notifications:** read, reply to and dismiss them.
- **Clipboard:** sync text and pictures both ways.
- **Auth codes:** copy codes from texts, email and Google Authenticator.
- **Media:** control playback and volume.

<br>

## <img src="https://api.iconify.design/material-symbols/rocket-launch-rounded.svg?color=%234F9CF9" width="24" height="24" valign="middle">&nbsp; Installation

1. Install Bridge on the phone and the computer from the links above.
2. Open it on the phone and follow the steps, then do the same on the computer.
3. Connect the phone by USB when asked. This is only needed for setup.

<details>
<summary>First launch on Mac, Windows and Linux</summary>
<br>

- **Mac:** open it once, then go to System Settings → Privacy & Security and click **Open Anyway**.
- **Windows:** click **More info → Run anyway**.
- **Linux:** unzip it, keep the files together and run `Bridge`.

</details>

See [setup and usage](docs/tips.md) for requirements, shortcuts and banking apps.

<br>

## <img src="https://api.iconify.design/material-symbols/schema-rounded.svg?color=%234F9CF9" width="24" height="24" valign="middle">&nbsp; How it works

<p align="center">
  <img src="assets/bridge-architecture.png" width="100%" alt="The computer reaches the Bridge app on the phone through an encrypted iroh tunnel (screen, sound, input and files) and Bluetooth LE (notifications, clipboard, media and auth codes). The Bridge app runs a helper with shell access that handles the screen, app windows, files and the authenticator." />
</p>

Notifications, clipboard, media and auth codes use Bluetooth when the phone is in range. Everything else goes through an encrypted [iroh](https://iroh.computer) connection, which is direct when possible and relayed when not. On the phone, Bridge starts a helper with shell privileges that runs [scrcpy](https://github.com/Genymobile/scrcpy)'s server. Root isn't required.

More about the [security](docs/security-model.md).

<br>

## <img src="https://api.iconify.design/material-symbols/terminal-rounded.svg?color=%234F9CF9" width="24" height="24" valign="middle">&nbsp; Built with

<p align="center">
  <img src="assets/bridge-stack.png" width="100%" alt="Phone: Kotlin and Jetpack Compose. Mac: Swift and SwiftUI. Windows and Linux: Rust and Slint. Shared: iroh and scrcpy." />
</p>

See the [full architecture](docs/how-it-works.md) or [build it from source](docs/building.md).

<br>

## <img src="https://api.iconify.design/material-symbols/shield-lock-rounded.svg?color=%234F9CF9" width="24" height="24" valign="middle">&nbsp; Privacy

- Connections are end-to-end encrypted. Relays can't read the data.
- Only paired computers can connect.
- There is no account. However, Bridge counts installs and how many devices use the relay (without names or addresses).

<br>

## <img src="https://api.iconify.design/material-symbols/map-rounded.svg?color=%234F9CF9" width="24" height="24" valign="middle">&nbsp; Roadmap

<p align="center">
  <img src="assets/bridge-roadmap.png" width="100%" alt="0.1: mirroring, notifications, clipboard, Mac app. 0.2: Windows app, Mac and PC at once. 0.3: files, media, auth codes, Linux alpha. 0.4: app windows, new design, own relay. Next, 0.5: desktop mode. The rest is listed below." />
</p>

- [ ] Desktop mode
- [ ] Stable Linux version
- [ ] More authenticator apps: 2FAS, Ente Auth, Proton Pass, Bitwarden and Microsoft
- [ ] Automatic pause for banking apps
- [ ] Approving new computers on the phone

To report a bug, use **Report a problem** in Bridge's Settings or [open an issue](https://github.com/Bonevane/Bridge/issues).

<br>

## <img src="https://api.iconify.design/material-symbols/shield-rounded.svg?color=%234F9CF9" width="24" height="24" valign="middle">&nbsp; Disclaimer

Bridge is an independent project. It isn't affiliated with Google, Apple, Microsoft or the projects it's built on.

It relies on USB debugging, which some banking and work apps don't allow. Only use Bridge with devices you own or have permission to control.

<p align="center">
  <img src="assets/bridge-usb-debugging.png" width="100%" alt="USB debugging is an Android developer setting that lets a computer you approve control the phone, install apps and read its files. Only tap Allow for computers you trust." />
</p>

<br>

## <img src="https://api.iconify.design/material-symbols/handshake-rounded.svg?color=%234F9CF9" width="24" height="24" valign="middle">&nbsp; Acknowledgements

- [scrcpy](https://github.com/Genymobile/scrcpy): screen capture and input
- [iroh](https://github.com/n0-computer/iroh) and [dumbpipe](https://github.com/n0-computer/dumbpipe): connectivity
- [Shizuku](https://github.com/RikkaApps/Shizuku) and [thedjchi's fork](https://github.com/thedjchi/Shizuku/wiki): the ADB client and starting the helper
- [Google Sans Flex](https://github.com/googlefonts/googlesans-flex): typeface
- [awesome-readme](https://github.com/matiassingers/awesome-readme#readme): for listing this README

Bridge is released under the [Apache License 2.0](LICENSE). See [NOTICE](NOTICE) for the licences of the parts it builds on.

<br>

<div align="center">

[![GitHub](https://img.shields.io/badge/GitHub-181717?style=flat&logo=github&logoColor=white)](https://github.com/bonevane)
[![Portfolio](https://img.shields.io/badge/Portfolio-4285F4?style=flat&logo=googlechrome&logoColor=white)](https://bonevane.dev)
[![Email](https://img.shields.io/badge/Email-34A853?style=flat&logo=gmail&logoColor=white)](mailto:rahmad.atomic44@gmail.com)

</div>

<p align="center">
  <sub>Made with &nbsp;<sub><img src="https://api.iconify.design/material-symbols/favorite-rounded.svg?color=%234F9CF9" width="14" height="14"></sub>&nbsp; by Bonevane</sub>
</p>
