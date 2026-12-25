<div align="center">
  <img src="assets/icon.png" width="96" alt="">

# VaultPass

A native password manager for **Mac, iPhone and iPad** that connects to your Vaultwarden or self-hosted Bitwarden server.

[Download for Mac](https://github.com/hwajin-me/homebrew-tap/releases?q=vaultpass-v) · [What’s new](https://github.com/hwajin-me/vaultpass/blob/main/CHANGELOG.md) · [Privacy](https://github.com/hwajin-me/vaultpass/blob/main/PRIVACY.md) · [Security](https://github.com/hwajin-me/vaultpass/blob/main/SECURITY.md)

</div>

![VaultPass on Mac with sample vault data](assets/collage.png)

## Get started

**Mac** · On Apple silicon with macOS 26 or later, download the ZIP from the [latest release](https://github.com/hwajin-me/homebrew-tap/releases?q=vaultpass-v), unzip it and move VaultPass to Applications. You can also install it with Homebrew.

```bash
brew tap hwajin-me/tap
brew install --cask hwajin-me/tap/vaultpass
```

Update later with:

```bash
brew update && brew upgrade --cask hwajin-me/tap/vaultpass
```

**iPhone and iPad** · Open your TestFlight invitation on a device with iOS or iPadOS 26 or later. Access depends on your testing group.

**Explore first** · Choose **Try Demo** on the sign-in screen to explore the sample vault without an account. Exit Demo discards your changes.

**First sign-in** · Enter your server address and sign in with your existing account. If you use two-step login, have your second factor ready. VaultPass does not host your account.

## Find and use your items

- **On Mac**, select a folder or collection in the sidebar, then choose an item to see its details. Use the menu bar for quick access and the Codes list for rotating verification codes.
- **On iPhone and iPad**, start in Home, browse Items or use Search. The Security tab groups checks that help you review saved logins.
- **In other apps**, enable VaultPass in AutoFill & Passwords for passwords, verification codes and passkeys. In Safari, enable the extension separately and choose which sites it can access.

| iPhone | iPad |
| --- | --- |
| ![Alpha Bank login and verification code on iPhone](assets/iphone.png) | ![Home with recent logins, folders and tags on iPad](assets/ipad.png) |

All screenshots use fictional records.

## Organize your vault

Group logins, cards, identities, secure notes and SSH keys in folders. Import and export SSH keys and certificates as OpenSSH, PEM, P8, CRT or CER, open P12 files, and build an SSH config entry for a key. Use collections for items shared through an organization. Link related records or choose a “Sign in with” account when editing a login.

- Generate passwords and passphrases, attach files and store verification codes with logins.
- Save certificate and key files up to 32 KiB as encrypted secure notes. To replace a file, delete the record and register the new file.
- Search certificates, SSH keys and API credentials **by name**. Hidden-field search also excludes their contents.
- Open a previously synced vault offline to read saved items. Reconnect to synchronize changes.

## Privacy and security

VaultPass encrypts vault contents on your device and syncs them with your chosen server. You can use Touch ID or Face ID on supported devices after setup. Keep your master password available for sign-in.

VaultPass contains no advertising or analytics SDKs. Website icons can send domains to icon providers. See the [privacy policy](https://github.com/hwajin-me/vaultpass/blob/main/PRIVACY.md) for optional services such as breach checks and iCloud sync, and the [security model](https://github.com/hwajin-me/vaultpass/blob/main/SECURITY.md) for key storage and protection limits.

## Shortcuts

| Shortcut | Action |
|---|---|
| ⌘F | Global search |
| ⌘N | New item |
| ⌘L | Lock vault |
| ⌘E | Edit selected item |
| ⌘S | Save edits |
| ⇧⌘C | Copy username |
| ⌥⌘C | Copy password |
| ⌥⇧⌘C | Copy website |
| ⌥ (hold) | Reveal masked fields |

## More information

[Accessibility](https://github.com/hwajin-me/vaultpass/blob/main/ACCESSIBILITY.md) · [Contributing](https://github.com/hwajin-me/vaultpass/blob/main/CONTRIBUTING.md) · [Architecture and testing](https://github.com/hwajin-me/vaultpass/blob/main/DEVELOPMENT.md) · [License](https://github.com/hwajin-me/vaultpass/blob/main/LICENSE)

## Credits

VaultPass began as a fork of [b0x42's Prizm](https://github.com/b0x42/prizm), © 2026 Benjamin (b0x42). It is now developed independently. The original copyright notice and license (MIT with the Commons Clause) are kept in [LICENSE](https://github.com/hwajin-me/vaultpass/blob/main/LICENSE).

---

*Not affiliated with Bitwarden, Inc., 8bit Solutions LLC, or the Vaultwarden project.*

Published downloads, Homebrew versions and release notes are managed in the [central distribution repository](https://github.com/hwajin-me/homebrew-tap).
