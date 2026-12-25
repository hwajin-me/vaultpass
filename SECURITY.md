# Security

VaultPass is a password manager. This document explains exactly how it protects your
data — what is encrypted, where keys live, what threats it defends against, and what
it does not. The goal is to let any developer or technically literate user audit the
implementation and decide whether to trust it. No black boxes.

---

## Reporting a Vulnerability

Please do **not** open a public GitHub issue for security vulnerabilities.

Report privately via GitHub's [Security Advisories](https://github.com/hwajin-me/vaultpass/security/advisories/new)
or email the maintainer directly (address in the GitHub profile). Include a description
of the issue, steps to reproduce, and any relevant log output or proof of concept.

---

## Encryption

### Data at rest

No vault data is ever written to disk in plaintext. Two kinds of encrypted material are
persisted: an **encrypted vault snapshot** for offline use (the server's ciphertext, unchanged;
see "Offline vault"), and the **encrypted user key**, stored in the macOS Keychain under
`kSecAttrAccessibleWhenUnlockedThisDeviceOnly` — accessible only when the Mac is
unlocked and only on this specific device, excluded from iCloud Keychain and backups.

| Data | How it is protected |
|------|---------------------|
| Vault items (passwords, card numbers, identities, notes, SSH keys, custom fields) | AES-256-CBC + HMAC-SHA256; decrypted in memory after unlock only; only ciphertext is cached on disk |
| File attachments | Two-layer AES-256-CBC + HMAC-SHA256; plaintext exists in memory only during upload/download; see "File Attachments" section |
| Master password | Never stored anywhere; used transiently during KDF and then discarded |
| Encrypted user key (`encUserKey`) | AES-256-CBC encrypted by the stretched master key; stored in Keychain |
| Access and refresh tokens | Stored in Keychain under `kSecAttrAccessibleWhenUnlockedThisDeviceOnly` |
| KDF parameters | Stored in Keychain; required for offline unlock |

### Offline vault

The last sync response is kept exactly as the server sent it: names, passwords and notes are
EncStrings that need your master password or Touch ID to open. The file is readable only by your
user account and is deleted on sign-out. Item counts, dates and which organisation an item belongs to are
not encrypted by the Bitwarden protocol and are therefore visible in that file. Offline, the vault is
read-only.

### AutoFill, passkeys and the Safari extension

- The AutoFill provider unlocks the same offline snapshot in its own process. macOS receives the
  site address, user name and passkey identifiers it needs to offer suggestions, never a secret.
- The macOS Safari extension holds no vault data. Each fill asks the running, unlocked app through a local
  socket; the app checks the code signature of the caller, the page's origin against the item's URIs,
  and a single-use grant that expires in seconds. One-time code seeds never leave the app. The
  extension is sandboxed with one extra entitlement, the shared App Group: no network, files or Keychain.
- On iPhone and iPad the Safari extension cannot ask the app, so it unlocks the offline snapshot in its own
  process with Face ID or Touch ID and can use the app's Keychain group. While unlocked it holds the
  vault keys, names, user names and website addresses; a password or code seed is decrypted only for
  the one login you choose. It locks after 60 seconds without use and at an absolute limit, and checks
  the page's address against the login again right before filling.
- Web pages cannot message either extension. The page script runs in Safari's isolated world, opens
  its menu and fills only on real clicks and keys, and every request from it is checked again outside the
  page. A page can send its own form by script, which may make VaultPass offer to save what it contains
  for that page's address; nothing is saved until you confirm. What remains: if
  a flaw in Safari itself let a page control its web content process, that page could ask for the
  names of, and fill, the logins saved for its own address (macOS), and read anything filled into it.
- "Show VaultPass in form fields" (the icon and menu inside a focused field) is off by default on both
  platforms: a page can focus its own fields by script, so it decides where the icon appears. Only a real
  tap or click opens the list (names and user names of the logins saved for that site; names of cards,
  with brand and last four digits, and of identities) or fills, and the list must stand still and
  uncovered before a choice counts. A card or a passport, licence, Social Security or resident registration
  number needs a second choice in the list, on a row that names the item and the site, after the list
  stood still again; the extension refuses such a fill without it. The menu fills the top page only: a
  card form in an embedded frame is filled from the toolbar button. On iPhone and iPad the extension
  decrypts cards and identities only to answer the menu and keeps none of them. For a sign-in whose password
  is asked on a second page, the iPhone and iPad extension keeps the chosen login's ID (no secret) for that
  tab for two minutes, in memory; the next page's password is filled only on the same site, after the
  native side matched the login to the new address again, and only while the Face ID session is open: it
  never prompts for Face ID without a tap. On iPhone and iPad turning it on also needs
  website access in Safari's extension settings: the extension's content script then runs on the HTTPS
  pages you allow, does nothing until a field it can fill is focused, and asks the extension's background
  script, which reads the tab's address from Safari itself (never from the page) and fills through the
  same checked path as the popup.
- Login data is never filled over plain HTTP (except on this Mac) or into embedded frames. Card data in a
  payment frame, and passport, licence or social security numbers, need an explicit confirmation each time.
- Items that require the master password again are never filled automatically.
- To order suggestions, VaultPass keeps the time each login was last filled, keyed by the item's random ID,
  in the App Group preferences. It holds no name, site or account, stays there while the vault is locked
  (the order would be lost otherwise) and is deleted on sign-out, account change or server change.
- A QuickType suggestion tapped in another app or browser reaches the provider without the page address
  (the system passes only the chosen identity), so the provider can check it only against the saved
  origin and cannot see whether the page itself is HTTP. Logins saved for an `http://` origin are
  therefore never completed from QuickType directly; the provider shows its list so the user chooses.

### Settings sync

Optional and off by default. Only preferences and the server address and account email are stored in your
iCloud key-value storage. Passwords, tokens, keys and vault data are never included.
Folder icons are stored as symbol names under the folder's random server ID, never its name; the order of
item sections and fields uses fixed names only, never your custom field names.

### Certificate and key searches

VaultPass matches certificates, SSH keys and API credentials by record name, including when hidden-field search is enabled. Avoid putting sensitive values in record names. See [activity history](#activity-history-recent-searches-views-and-uses) for how queries are handled.

### Key and certificate files

- Imported keys are loaded with CryptoKit or Security.framework before they are accepted. RSA keys read from OpenSSH files are checked for consistent framing only.
- P12 and PFX files open in memory. Nothing is added to the system keychain and the file password is not saved.
- Exported private keys are **not encrypted**. VaultPass asks first, applies the item's re-prompt and refuses items whose collection hides passwords. On the Mac the file is readable only by you.
- SSH config values with quotes, backslashes or line breaks are refused, so a shared item cannot add directives such as `ProxyCommand`. Imported config files are never run and `Include` is not followed.

### Activity history (recent searches, views and uses)

Optional and off by default ("Sync encrypted activity history"). Each device writes one AES-256-GCM
sealed value to iCloud key-value storage, under a key named by an HMAC of the account, never its email or
server. The sealing key is derived with HKDF-SHA256 (RFC 5869) from the vault's user key, so the history
can only be read while the vault is unlocked.

The AutoFill extension opens the same history, to suggest and add recent searches: it holds a copy of the
user key only while its own unlock lasts (it already holds the decrypted logins then) and drops it on
lock. It learns that the history is on from the App Group, which holds only that yes/no setting. The
Safari extension never opens the history.

### Clipboard

Copied secrets are marked as concealed and removed after 30 seconds, on lock, on sign-out and when VaultPass
quits, unless something else was copied since.

### Data in transit

All API communication uses HTTPS/TLS. Vault data is **encrypted before it leaves the
device** — when creating or editing an item, the client encrypts the plaintext fields
using the vault symmetric keys and sends only ciphertext to the server. The server
never receives plaintext vault content or the master key at any point.

Authentication sends a one-way derived hash (`serverHash`) rather than the master
password itself.

**Hostile-server defences.** The server is not trusted to choose how much protection
the master password gets, or how ciphertext is authenticated:

- *KDF floor.* Before anything derived from the master password is sent, VaultPass refuses
  parameters below Bitwarden's client minimums (PBKDF2-SHA256 5,000 iterations; Argon2id
  2 iterations, 16 MiB, parallelism 1; source: `bitwarden/clients`
  `libs/key-management/src/models/kdf-config.ts`). PBKDF2 below 600,000 iterations
  (OWASP 2023) signs in with a warning.
- *KDF pin.* The last accepted parameters are kept per server and account in the
  Keychain (they survive sign-out). Weaker parameters than before need explicit
  confirmation; refusing stops sign-in before the password hash is sent.
- *No MAC stripping.* Type 0 (AES-CBC without HMAC) ciphertext is refused whenever the
  key has a MAC part, and always for the user key, private key and organization keys.
  An account whose user key is still type 0 must be upgraded in the Bitwarden web vault.
- *Bounded responses.* Response bodies are streamed with per-endpoint limits (256 MiB
  for sync, 16 MiB otherwise). Plain HTTP is refused, and a redirect is followed only to
  the same HTTPS host and port, so bearer tokens never go to another host.
- *Organization key pinning (trust on first use).* Organization keys arrive wrapped to
  the user's RSA public key, and the server chooses what it wraps: a malicious server
  can substitute its own key and read items saved into the organization afterwards. The
  protocol cannot prevent this. VaultPass pins an HMAC-SHA256 fingerprint of each
  organization key per account in the Keychain (keyed with a random per-account secret).
  When a key changes, saving into that organization is blocked until the user confirms
  the rotation. **Limits:** the first key seen is trusted; items the server already
  holds cannot be protected by pinning; a user who confirms a substituted key accepts it.

### Algorithms

| Algorithm | Purpose | Implementation |
|-----------|---------|----------------|
| AES-256-CBC + PKCS7 | Vault item encryption / decryption | CommonCrypto (`kCCAlgorithmAES128`, 256-bit key) |
| AES-256-CBC + PKCS7 (Bitwarden binary blob) | File attachment blob encryption | CommonCrypto; blob format: IV(16) ‖ ciphertext ‖ HMAC(32) per Bitwarden Security Whitepaper §4 |
| HMAC-SHA256 | MAC verification (Encrypt-then-MAC) for both vault items and attachments | CryptoKit `HMAC<SHA256>` |
| PBKDF2-SHA256 | Master key derivation (PBKDF2 accounts) | CommonCrypto `CCKeyDerivationPBKDF` |
| Argon2id | Master key derivation (Argon2id accounts) | `Argon2Swift` — thin wrapper around the reference C implementation |
| HKDF-SHA256 | Key stretching | CryptoKit `HKDF<SHA256>` (RFC 5869) |
| RSA-OAEP-SHA1 | Organisation key unwrapping | `Security.framework` `SecKeyCreateDecryptedData` with `kSecKeyAlgorithmRSAEncryptionOAEPSHA1`; SHA-1 is a Bitwarden protocol requirement (Whitepaper §4), not a free choice |

No hand-rolled cryptographic algorithms are used. All implementations are Apple system
frameworks or the vendored `Argon2Swift` package (Argon2id is not provided by Apple
frameworks).

---

## Key Management

### Where keys live

| Key material | Storage | Lifetime |
|---|---|---|
| Master key (32 bytes) | In-memory only | Derived on login/unlock; zeroed on lock or sign-out |
| Stretched keys (enc + mac, 64 bytes) | In-memory only | Derived from master key; zeroed on lock |
| Vault symmetric keys (enc + mac) | In-memory only | Decrypted from `encUserKey`; zeroed on lock |
| RSA private key (PKCS#8, variable) | In-memory only (`actor` state) | Decrypted from `profile.privateKey` EncString during sync; zeroed on lock |
| Organisation symmetric keys (64 bytes each) | In-memory only (`OrgKeyCache` actor) | RSA-OAEP-SHA1 unwrapped from `RawOrganization.key` during sync; zeroed and cleared from `OrgKeyCache` on lock |
| Encrypted user key (`encUserKey`) | macOS Keychain | Persisted across sessions; deleted on sign-out |
| Biometric vault key (64 bytes) | macOS Keychain (biometric-gated) | Created on user opt-in; deleted on sign-out, disable, or biometric invalidation |
| "Never lock" vault key (64 bytes) | Keychain, this device only, **not** biometric-gated | Only while "Never lock" is on; deleted when you lock by hand, on sign-out or when turned off |
| Access token | macOS Keychain | Persisted across sessions; deleted on sign-out |
| Refresh token | macOS Keychain | Persisted across sessions; deleted on sign-out |
| KDF parameters | macOS Keychain | Persisted across sessions; deleted on sign-out |
| Device identifier (UUID) | macOS Keychain | Stable across sessions; deleted on sign-out |

### Key lifecycle

1. **Login** — master password + email → KDF (PBKDF2 or Argon2id) → master key →
   HKDF → stretched keys → decrypt `encUserKey` → vault symmetric keys. All in memory.
2. **Sync (organisation keys)** — `SyncRepositoryImpl.sync()` performs additional key
   setup when the account belongs to one or more organisations:
   a. Decrypt `profile.privateKey` EncString with vault symmetric keys → raw RSA private key (PKCS#8); held in actor state.
   b. For each `RawOrganization` in the sync response, strip the PKCS#8 wrapper, import the RSA private key via `SecKeyCreateWithData`, and decrypt `RawOrganization.key` (a Type-4 EncString) with `SecKeyCreateDecryptedData` / `kSecKeyAlgorithmRSAEncryptionOAEPSHA1` → 64-byte org symmetric key.
   c. Store each org key in `OrgKeyCache` keyed by `organizationId`.
   d. Org cipher fields are then decrypted using the org symmetric key rather than the personal vault key, with collection names decrypted via the same org key.
3. **Lock** — all in-memory key material is zeroed. `OrgKeyCache` is cleared: each
   `CryptoKeys` entry's underlying `Data` bytes are overwritten with zeros before the
   dictionary entry is removed. Keychain entries are retained so the vault can be
   unlocked offline without re-authenticating to the server.
4. **Sign out** — all in-memory key material is zeroed and all Keychain entries for
   the account are deleted. The app returns to a blank login screen.

### Biometric vault key (Touch ID / Face ID)

When the user enables biometric unlock, the vault symmetric keys (`CryptoKeys`, 64
bytes: 32-byte encryption key + 32-byte MAC key) are stored in a separate macOS
Keychain item protected by `SecAccessControl` with `.biometryCurrentSet`.

| Property | Value |
|---|---|
| What is stored | `CryptoKeys` — 64 bytes (encryptionKey ‖ macKey) |
| Access control | `.biometryCurrentSet` — requires successful biometric evaluation; invalidated if fingerprints are added or removed |
| Keychain class | `kSecClassGenericPassword` with `kSecUseDataProtectionKeychain: true` |
| Synchronizable | `kSecAttrSynchronizable` is NOT set — device-only, never backed up or synced to iCloud |
| Access group | Inferred from `keychain-access-groups` entitlement — not accessible to other apps |
| Created when | User explicitly opts in (enrollment prompt or Settings toggle), vault must be unlocked |
| Deleted when | Sign-out, user disables toggle, or biometric enrollment changes (`.biometryCurrentSet` invalidation) |

The master password is **never** stored in the biometric Keychain item. Only the
already-derived vault symmetric keys are cached. On biometric unlock, the keys are
read directly and passed to `VaultPassCryptoService.unlockWith(keys:)`, skipping the KDF
entirely.

---

### "Never lock" vault key

Settings > Security > Never lock is off by default. Turning it on asks for confirmation and stores the
64-byte vault key in the app's own Keychain entry **without** a biometric or password gate, so VaultPass
opens by itself, also after a restart.

- **What you give up**: anyone who can use your unlocked device and user account can open the vault.
  Malware that can read the app's Keychain entries gets the vault key.
- **What still holds**: the entry is `WhenUnlockedThisDeviceOnly`, so it is encrypted while the device is
  locked and never leaves it through iCloud Keychain or a restore to another device. Items that ask for the master password
  again still ask.
- **Scope**: one account on one device. The choice is never part of the synced settings.
- **Locking by hand** deletes the key, so the vault stays locked across restarts until you unlock it;
  that unlock stores the key again. Switching to another account is not a lock by hand: the account you
  leave keeps its key and opens again when you return. Turning the setting off or signing out deletes it for good.
- **Organizations**: a "Maximum vault timeout" policy turns the setting off and keeps it unavailable.
  The policy arrives with the vault, so a vault that was set to never lock before can open once more.

## File Attachments

Attachments use the Bitwarden two-layer client-side encryption scheme (Security Whitepaper §4).
No plaintext file content is ever sent to the server.

### Encryption scheme

Three encrypted artifacts are produced per attachment:

| Artifact | What it is | How it is encrypted |
|---|---|---|
| Encrypted file blob | The full file contents | AES-256-CBC + HMAC-SHA256 using the per-attachment key; binary layout: IV(16) ‖ ciphertext ‖ HMAC(32) |
| Encrypted attachment key | 64-byte random per-attachment key | EncString type-2 (AES-256-CBC + HMAC-SHA256) using the cipher key |
| Encrypted file name | The original file name | EncString type-2 (AES-256-CBC + HMAC-SHA256) using the cipher key |

The **cipher key** is either the vault symmetric key or a per-item key (if the cipher has
one). The **attachment key** is a freshly generated 64-byte random value for each upload.

### Key locations

| Key material | Storage | Lifetime |
|---|---|---|
| Per-attachment key (64 bytes) | In-memory only | Exists from the start of `upload()` until it returns; zeroed in `defer` |
| Cipher key (64 bytes) | In-memory only | Passed in from the calling use case; never persisted by the repository |
| Encrypted attachment key (EncString) | Bitwarden/Vaultwarden server | Stored as part of the cipher metadata; decrypted on demand during download |

### Temp file lifecycle (Open action)

When a user opens an attachment, the decrypted plaintext is written to a system temp
directory file and opened with the default application. The temp file is:

1. Overwritten with zeros then deleted after **30 seconds** (deadline-based cleanup).
2. Cleaned up on every **foreground transition** (`NSApplication.didBecomeActiveNotification`).

The 30-second window is a trade-off: long enough for the application to load the file,
short enough to limit plaintext exposure if the user switches away without closing the file.

### Upload-incomplete state

If a network failure occurs after the server creates attachment metadata but before the
encrypted blob is fully uploaded, the attachment is marked `isUploadIncomplete = true`.
The server retains the empty metadata record. The client shows a "Retry" action which:
1. Deletes the orphaned metadata record via `DELETE /api/ciphers/{id}/attachment/{attachmentId}`.
2. Performs a fresh upload as a new attachment.

### Threat model additions

- **Server sees only ciphertext** — attachment keys and file contents are encrypted
  before the first API call; the server never receives plaintext.
- **Per-attachment key isolation** — each file is encrypted with an independent 64-byte
  key; compromising one attachment key does not expose other attachments.
- **Temp file exposure window** — the plaintext is on disk for at most 30 seconds after
  opening. A disk image captured during this window could recover the file content.
  Full-disk encryption (FileVault) is strongly recommended.
- **Memory during upload/download** — raw file bytes are held in memory only for the
  duration of the operation, then zeroed. A memory dump during an active upload/download
  could reveal the plaintext.

---

## Verification Codes (TOTP)

VaultPass can show the current one-time code for any Login that has a TOTP seed, in the
item's detail pane and in a "Codes" list.

- **Where codes come from** — The seed is already in your synced vault and is decrypted with
  the rest of the item. A code is derived from it on demand using RFC 6238 (TOTP) on top of
  RFC 4226 (HOTP), with HMAC-SHA-1, HMAC-SHA-256, or HMAC-SHA-512 as the seed specifies.
  The HMAC comes from Apple CryptoKit, behind `VaultPassCryptoService`; nothing is hand-rolled.
  It is verified against the RFC 6238 Appendix B and RFC 4226 Appendix D test vectors.
- **SHA-1** — SHA-1 is the RFC 6238 default and what almost every service issues. Its known
  weakness is collision resistance, which HMAC does not depend on, so HMAC-SHA-1 is still a
  sound way to compute a one-time code.
- **Nothing is stored or logged** — Codes and parsed seeds are never written to disk, the
  Keychain, or the logs. Only a count of items whose code is unavailable is logged.
- **Seed never shown or copied** — Only the generated code is displayed. "Copy Code" copies
  the current code (no spaces) and clears it from the clipboard after 30 seconds. There is no
  command that copies the raw seed.
- **Always visible, by design** — Codes stay visible without a hide timeout, like other
  authenticator apps. This is a documented, narrow exception in the Constitution (§III,
  proposal [#72](https://github.com/b0x42/prizm/issues/72)). It is bounded: a code is useless
  after at most one validity period (30 s by default); codes are removed when the vault locks,
  when the app is hidden or all its windows are minimized, and when no code view is on
  screen; and nothing is generated or refreshed while the vault is locked.
- **Memory** — The decoded secret is copied into a private buffer that is overwritten after
  each code is computed. This is best effort: Swift `Data` is copy-on-write and CryptoKit
  makes its own copy of the key, so some copies cannot be zeroed, and the seed `String`
  already lives in the unlocked vault.
- **Not supported** — Steam-style seeds and HOTP links show "Code unavailable" rather than a
  wrong code.

---

## Threat Model

### What this app defends against

- **Server compromise** — The server never receives the master password, master key,
  or plaintext vault data. A fully compromised server exposes only ciphertext; an
  attacker must still brute-force the KDF to decrypt it.
- **Disk / at-rest compromise** — Vault data is never on disk in plaintext. The
  encrypted user key in the Keychain cannot be decrypted without the master password.
- **Memory dump after lock** — All key material is zeroed on lock. A memory dump
  taken after the vault locks reveals no usable keys.
- **Clipboard sniffing** — Copied secrets are automatically cleared from the clipboard
  after 30 seconds (best-effort on app quit).
- **Network eavesdropping** — All server communication uses HTTPS/TLS. Vault payloads
  are encrypted before transmission regardless.

### What this app does NOT protect against

- **Compromised macOS installation** — The app relies on macOS sandboxing, Keychain
  integrity, and process isolation. A rootkit or kernel exploit invalidates these
  guarantees.
- **Shoulder-surfing or screen capture of verification codes** — Codes are shown on screen
  while the vault is unlocked. Anyone who can see or record the screen can read them, and a
  wrong device clock produces codes the service will reject.
- **Debugger or memory inspector while unlocked** — While the vault is unlocked, key
  material exists in process memory. An attacker with `task_for_pid` or debugger
  access can read it.
- **Keylogger** — The master password is entered via the keyboard. A keylogger can
  capture it before it reaches the app.
- **Physical access while the Mac is unlocked** — Keychain items with
  `WhenUnlockedThisDeviceOnly` are accessible to the app whenever the Mac is in an
  unlocked state.
- **TLS interception (MitM on server identity)** — Certificate pinning is not
  implemented. TLS validation relies on the system trust store.
- **Organisation vault access control** — Org keys are RSA-unwrapped client-side; the
  server cannot selectively withhold an org key without breaking sync entirely.
  Role enforcement (owner / admin / manager / user) is applied in the UI layer only
  (e.g., collection management is hidden for non-admin roles). A determined attacker
  with full memory access while the vault is unlocked could bypass these UI gates and
  read or modify org ciphers they have a key for.

---

## Runtime Protections

The app is built with App Sandbox and Hardened Runtime enabled:

- Outbound network connections: allowed (Bitwarden/Vaultwarden API, icon service)
- Inbound network connections: denied
- File system access: read-only, user-selected files only
- No access to camera, microphone, contacts, calendars, location, Bluetooth, USB, or printing

---

## Standards and References

- [Bitwarden Security Whitepaper](https://bitwarden.com/help/bitwarden-security-white-paper/) — vault architecture, key derivation, encryption flow, attachment encryption (§4)
- [RFC 5869](https://tools.ietf.org/html/rfc5869) — HKDF
- [RFC 8018](https://tools.ietf.org/html/rfc8018) / [NIST SP 800-132](https://csrc.nist.gov/publications/detail/sp/800-132/final) — PBKDF2
- [RFC 9106](https://tools.ietf.org/html/rfc9106) — Argon2id
- [NIST SP 800-107](https://csrc.nist.gov/publications/detail/sp/800-107/rev-1/final) — HMAC
