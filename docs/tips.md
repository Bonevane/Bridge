# Setup and usage

[← Back to the README](../README.md)

## <img src="https://api.iconify.design/material-symbols/rocket-launch-rounded.svg?color=%234F9CF9" width="24" height="24" valign="middle">&nbsp; Setup

**What you need:** an arm64 phone with Android 11 or newer (nearly every phone from the last several years), and a Mac with Apple silicon on macOS 13 or newer, a PC with Windows 10 or newer, or 64-bit Linux.

1. Open Bridge on the computer and scan the QR code with the phone to install it there. Allow installs from your browser if asked.
2. Open Bridge on the phone and follow it until it says **Plug in, just this once**.
3. Plug the phone into the computer. Click **Continue** there if it doesn't move on by itself.
4. When the phone asks "Allow USB debugging?", tick **Always allow** and tap Allow. It asks twice: once for the computer, once for Bridge itself.

The first time on each Wi-Fi network, Android may also ask "Allow wireless debugging on this network?". Tick *Always allow* there too.

**Without a cable:** tap **No cable?** during the phone's setup and pair with a ticket instead.

**Xiaomi, Oppo, Realme, OnePlus, Samsung, Huawei, Honor and others** have extra switches that can block setup or stop Bridge in the background. Bridge shows the ones your phone needs.

<div align="center">

| Setup on a Mac: first the phone | Then the Mac |
| :---: | :---: |
| <img src="../assets/setup-mac-phone.png" width="400" alt="Start on Your Phone: install Bridge, open it and follow along" /> | <img src="../assets/setup-mac-connect.png" width="400" alt="Connect It to This Mac: plug the phone in and tap Allow" /> |

| Setup on Windows and Linux: first the phone | Then the computer |
| :---: | :---: |
| <img src="../assets/setup-pc-phone.png" width="400" alt="Start on Your Phone" /> | <img src="../assets/setup-pc-connect.png" width="400" alt="Connect It to This Computer" /> |

</div>

### On each computer

- **Mac:** it asks for Bluetooth and Notifications the first time. Both are needed when the phone is close.
- **Windows:** don't pair the phone in Windows' own Bluetooth settings. It stops Bridge's link from working (Bridge notices and offers to unpair it). Windows N also needs Microsoft's free Media Feature Pack for mirroring.
- **Linux:** needs BlueZ and, on X11, `libxkbcommon-x11`, which nearly every desktop has. GNOME shows no tray icon without the AppIndicator extension, and only KDE's notifications have a Reply box.

A Mac and a PC can be linked to the phone at the same time.

## <img src="https://api.iconify.design/material-symbols/public-rounded.svg?color=%234F9CF9" width="24" height="24" valign="middle">&nbsp; Nearby or Anywhere

- **Nearby:** the phone and computer talk over Bluetooth, and the phone uses no internet until you mirror.
- **Anywhere:** the computer can reach the phone from any network. It uses a little data and more battery.

Switch between them at the top of Bridge on the phone, or in its menu on the computer.

<p align="center">
  <img src="../assets/screenshot-phone.png" height="420" alt="Bridge on the phone, set to Nearby" />
</p>

## <img src="https://api.iconify.design/material-symbols/bolt-rounded.svg?color=%234F9CF9" width="24" height="24" valign="middle">&nbsp; Shortcuts

Use Ctrl instead of ⌘ on Windows and Linux.

| Action | Shortcut |
| :--- | :--- |
| **Back** | ⌘B, or right-click |
| **Home** | ⌘H |
| **Recent apps** | ⌘R |
| **Notifications** | ⌘N |
| **Power** | ⌘P |
| **Phone's screen off** | ⌘O |

The same things, plus volume, rotate, screenshot and files, are buttons beside the picture.

## <img src="https://api.iconify.design/material-symbols/star-rounded.svg?color=%234F9CF9" width="24" height="24" valign="middle">&nbsp; Notes

- **Files** you drop on the phone's window go to its Download folder. Interrupted transfers carry on where they stopped.
- **Mirroring ends after an hour,** with a warning a minute before, so a forgotten window doesn't use up the relay everyone shares.
- **Auth codes** are off until you turn them on in Bridge on the phone. Codes from texts and email then arrive with a **Copy** button and stay for ten minutes.
- **Apps on a locked phone** need your PIN, unless you turn on *Open apps while locked* (Android 13 or newer).

## <img src="https://api.iconify.design/material-symbols/shield-lock-rounded.svg?color=%234F9CF9" width="24" height="24" valign="middle">&nbsp; Banking apps

Many banking apps refuse to run while USB debugging is on. You can:

- **Pause Bridge** from its Quick Settings tile when one complains.
- **Turn off *Keep ready*,** and USB debugging goes off by itself after every session.
- **Turn off Developer options** after setup, for apps that look for those instead. Do it **on Wi-Fi**: Bridge has to restart its helper, and Android only allows that on Wi-Fi. A few seconds later, mobile data works again.

<p align="center">
  <img src="../assets/screenshot-tile.png" height="420" alt="The Pause Bridge tile in Quick Settings" />
</p>
