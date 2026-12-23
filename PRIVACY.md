---
title: Privacy Policy
permalink: /privacy/
---

# VaultPass Privacy Policy

Effective date: 2026-12-17

VaultPass is a client for a Bitwarden-compatible server you choose. You do not create an account with the VaultPass developer. VaultPass includes no analytics, advertising or tracking SDKs, and the developer does not operate a service that receives your vault.

## Network requests and recipients

Your vault contents are end-to-end encrypted on your device before synchronization with your selected server. The master password and decrypted vault are not sent to that server. Authentication and server API calls do send account identifiers such as your email, authentication proofs, session tokens, device information and request metadata; these are not all end-to-end encrypted vault fields. The server operator controls its own retention and privacy practices. Network providers also see connection metadata such as your IP address.

Website icons: the icon loader sends website domain names (not passwords or full saved URLs) to your server's HTTPS icon service, including a configured icon endpoint override. For Bitwarden cloud it uses icons.bitwarden.net or icons.bitwarden.eu. These operators can see the requested domains and connection metadata. There is currently no user-facing switch to disable website icon requests. Private/local domains are filtered. Custom remote image icons can also contact the HTTPS image host specified in an item.

Security Check uses the Have I Been Pwned Pwned Passwords range API at api.pwnedpasswords.com. It hashes a password locally with SHA-1 and sends only the first five hexadecimal characters of the hash; returned suffixes are compared locally (k-anonymity). It does not send the password or complete hash. The service receives the prefix and connection metadata.

Email forwarding providers are contacted only when you configure and use them. Requests go to the selected provider or configured server with the API credential and alias-generation inputs required by that provider (for example domain and description). Their policies apply.

Optional settings synchronization uses Apple's iCloud key-value storage for non-secret preferences only. It does not synchronize vault secrets, authentication tokens or biometric keys through that settings store.

Share item progress is off by default. When enabled, VaultPass uses Bonjour to discover devices on your local network. Nearby devices can see that VaultPass is running and observe the timing and size of encrypted updates. The updates contain item identifiers, counts, a random source identifier, a timestamp and pause state. Devices using the same unlocked vault and server can read these updates. If iCloud settings sync is also enabled, VaultPass sends encrypted progress through iCloud key-value storage. Large iCloud updates omit item identifiers. Devices ignore updates older than one minute, although encrypted records can remain in iCloud after an interruption. Only the vault server confirms changes.

During a continued bulk operation on iOS, VaultPass defers automatic vault locking, including the device-lock trigger. Manual locking stops the queue. The Lock Screen can show progress counts and controls. A request already sent to the server may finish after cancellation.

Activity history sync is a separate option, off by default on each device. When enabled, VaultPass encrypts recent search terms and the identifiers of recently viewed and used items with a key derived from your unlocked vault key before storing them in Apple's iCloud key-value storage. Each vault has separate history. Searches made with password and hidden-field matching enabled are excluded. Other search terms can still contain personal information. Locking clears the decrypted history from memory.

To remove history from the synced lists, use Clear Synced Activity History in iCloud Settings while the vault is unlocked. Devices receive deletions when they sync. Turning sync off on one device stops future updates on that device and does not delete previous iCloud records. Encrypted records from offline devices may remain in iCloud.

On macOS, the direct-download build checks a GitHub-hosted release feed (including its release CDN) and can download updates from GitHub. These requests disclose normal connection metadata and may use a conditional request identifier. The App Store build excludes this updater. The iOS app does not use it.

## On your device

Secrets and authentication material are stored using the system Keychain. VaultPass keeps an encrypted offline vault cache and uses an App Group and shared Keychain access so its app and credential/Safari extensions can cooperate. Preferences and non-secret metadata are also stored locally. Decrypted vault data is used in memory while unlocked; locking clears active decrypted state. Device security and other software with access to your device still matter.

If you choose a plain JSON export, VaultPass writes unencrypted vault data to the location you select. Other apps, backups or sync services with access to that location may read the file. If you move a plain import file to the Trash from VaultPass, it can still be restored until the Trash is emptied.

Copying a secret places it on the system clipboard so another app can paste it. VaultPass marks copied secrets as concealed on macOS and restricts clipboard propagation where the platform supports it. It schedules clearing according to the clipboard timeout and avoids overwriting a newer clipboard value. Other apps or clipboard tools may read or retain copied content before it clears; clearing is not a guarantee against that access.

## Children and contact

VaultPass is not directed to children and does not knowingly collect children's personal information. Your chosen server and any configured services have their own terms and age requirements.

For privacy questions or reports, open an issue at [hwajin-me/vaultpass](https://github.com/hwajin-me/vaultpass/issues). Issues are public: do not include passwords, vault exports, tokens or other private information. Policy changes will be published here with an updated effective date.
