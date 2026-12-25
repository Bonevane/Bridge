# Security

[← Back to the README](../README.md)

## <img src="https://api.iconify.design/material-symbols/public-rounded.svg?color=%234F9CF9" width="24" height="24" valign="middle">&nbsp; What's reachable

| When | USB debugging | Open to the network |
| :--- | :--- | :--- |
| **Idle, Keep ready on** (default) | On, for the cable only | Nothing |
| **Idle, Keep ready off** | Off | Nothing |
| **Starting the helper** | On | Wireless debugging for about a second, on Wi-Fi networks you approved, behind Android's own key check |
| **During a session** | On, for the cable only | Nothing. Bridge's own ports are on the phone's loopback |

In Anywhere mode the phone also keeps an outgoing connection to the tunnel.

## <img src="https://api.iconify.design/material-symbols/route-rounded.svg?color=%234F9CF9" width="24" height="24" valign="middle">&nbsp; Connections

- **Over the internet:** a computer needs both the ticket and the pairing secret. Traffic is end-to-end encrypted, and relays only pass on what they can't read.
- **Over Bluetooth:** both sides prove they know the pairing secret before anything is sent. The Mac uses a bonded, encrypted link. Windows and Linux use AES-GCM with keys made from the pairing secret.
- **On the phone:** other apps can reach the loopback ports, but every connection has to prove it knows the pairing secret. Bridge and its helper check each other the same way.
- **On the computer:** the ticket and secret are kept in the Keychain on the Mac, under DPAPI on Windows, and in the keyring on Linux (or a file only you can read).

## <img src="https://api.iconify.design/material-symbols/password-rounded.svg?color=%234F9CF9" width="24" height="24" valign="middle">&nbsp; Pairing secret

The phone makes 32 random bytes once. The computer gets them over USB during setup, or as part of a copied ticket. **New identity** on the phone replaces both the secret and the ticket.

## <img src="https://api.iconify.design/material-symbols/shield-lock-rounded.svg?color=%234F9CF9" width="24" height="24" valign="middle">&nbsp; Off until you turn them on

- **Auth codes:** with this off, Bridge doesn't look for codes or read Google Authenticator. With it on, they travel like notifications, and a copied code is cleared from the computer's clipboard after a minute.
- **Open apps while locked:** with this off, opening an app on a locked phone needs the PIN.

## <img src="https://api.iconify.design/material-symbols/category-rounded.svg?color=%234F9CF9" width="24" height="24" valign="middle">&nbsp; What Bridge counts

- **Installs:** each app reports once which app it is, its version and the system's version.
- **Relay use:** how many devices use Bridge's relay each day, by a scrambled form of their key.

No names or addresses are kept.
