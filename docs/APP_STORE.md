# App Store distribution

Owner checklist for macOS and iOS/iPadOS:

- App Store Connect record: [6848532958](https://appstoreconnect.apple.com/apps/6848532958), bundle ID `us.myong.vaultpass`. macOS and iOS share it as a Universal Purchase (same bundle ID); add the macOS platform to the record if it is not there yet. Both platforms ship the same version (1.0.0 at launch); raise `CURRENT_PROJECT_VERSION` for every upload. Register the Safari and AutoFill extension identifiers with matching App Group, Keychain, AutoFill and iCloud capabilities as applicable. Keep certificates and signing configuration local.
- Publish [PRIVACY.md](../PRIVACY.md) at https://vaultpass.myong.us/privacy/ used by both apps and enter it in App Store Connect. Confirm it is publicly accessible before submission.
- Complete App Privacy separately for each platform from that policy. “Data Not Collected” by the developer is the expected starting answer: there is no developer account service, analytics or advertising. Before finalizing, assess Apple's definition of collection and third-party partners: chosen servers receive account/API data and encrypted vaults, icon providers receive domains, HIBP receives hash prefixes, forwarding providers receive configured alias inputs, and Apple receives optional non-secret settings and, with separate opt-in, encrypted activity history. Do not assume these qualify for exemptions automatically.
- Export compliance: both app Info.plists set `ITSAppUsesNonExemptEncryption` to `NO`, so App Store Connect no longer asks for each build. This records the owner's answer: standard encryption algorithms (in addition to Apple's), available in France, no documentation required. If the encryption or that answer changes (for example a proprietary algorithm), update the key, or remove it and answer in App Store Connect again.
- Complete the current age-rating questionnaire based on features, web access and user content. Select Productivity; the Mac plist declares `public.app-category.productivity`.
- Capture demonstration data only. Common screenshot sizes: iPhone 6.9-inch portrait 1320 × 2868 (or accepted 1290 × 2796); iPad 13-inch portrait 2064 × 2752 (or accepted 2048 × 2732); Mac 16:10 such as 1280 × 800 or 2560 × 1600. Confirm current accepted device slots and dimensions in App Store Connect before capture. Include iPad because the app supports it.
- Check LICENSE and its Commons Clause restriction before selling the app or related services. Selling may require permission from the upstream licensor. Confirm the planned distribution with the rights holder; this checklist is not legal advice.

## Archive and export

Run `Scripts/appstore-archive.sh macos` or `Scripts/appstore-archive.sh ios`. This archives Release with automatic signing, the team from `Scripts/team-id.sh`, and provisioning updates. The Mac command uses `VaultPass/AppStore.xcconfig` to set `APP_STORE`. Exports use method `app-store-connect`, destination `export`, and go into ignored `dist/appstore/<platform>/`. Post-export Mac checks inspect the archived binary for the updater symbol and manifests in every app/extension/resource bundle.

The script never uploads. Validate the signed package, version/build numbers, entitlements and embedded extensions, then upload through Transporter or `xcrun altool --upload-app` with an App Store Connect API key. Build and test on supported devices before submission. Confirm the App Store build has no update-check UI. Manage iOS signing and release settings directly in the `-iOS` targets of `VaultPass/VaultPass.xcodeproj` using Xcode.

## Review notes template

Use the following notes in App Store Connect. Supply a dedicated test account privately for server and extension verification.

```
Choose Try Demo on the sign-in or lock screen, or
use Help > Try Demo (macOS) / Settings > Try Demo (iOS). No credentials or server are needed
for the sample vault. Open Atlas Workspace to view a rotating verification
code and edit a login. Open Active Directory LDAP to inspect custom fields.
Search for Travel Visa, create a note with +, or open Security Check to see
the intentionally reused sample password. Exit Demo discards all edits.

Open the account menu above the demo list to simulate Vaultwarden logins.
Alex · Atlas can edit Atlas Team and access Finance. Sam · Atlas can read
Atlas Team. Switch between them to see the same shared entries. Alex · Home
uses the same email on another simulated server with a separate personal vault.
Select Alex · Atlas → Large Vault and search for "Load 10000" to inspect the
last of 10,000 read-only test items. Reset Demo restores all sample accounts.

Demo items are kept in memory. They are never sent to AutoFill, Safari or
a server. To review live sync and extension workflows use this test account:

Demo Bitwarden-compatible server URL: <public HTTPS server>
Username: <demo account>
Master password: <demo password>
Two-factor access: <stable reviewer instructions, if enabled>

Sign in with this server/account, unlock, open a login, and copy or edit
its demo fields. Security Check is available for demonstration data.
iOS/iPadOS: Settings > General > AutoFill & Passwords > enable VaultPass.
macOS: System Settings > General > AutoFill & Passwords > enable VaultPass.
Safari on macOS: Safari > Settings > Extensions > enable VaultPass and
allow access to the demonstration site; open the extension to pick a login.
A server account is required only for connected features.
App Store builds receive updates through the App Store.
```

Verify settings labels on supported OS versions. Keep the server available throughout review and explain any unavailable features.

## Guideline checks

- 2.4.5(vii): the Mac direct-download updater is excluded by `APP_STORE`; updates use the App Store.
- 5.1.1: publish the privacy policy, retain accessible in-app links and supply accurate App Privacy answers.
- 4.2: explain the native vault, offline access, AutoFill and Safari integration; supply a functioning demo account.
- 2.3.7: metadata must not use other brands' names to attract searches. Review title, subtitle and keywords; describe interoperability factually without implying affiliation.

## Public policy and update feed

Owner prerequisites: configure DNS CNAME `vaultpass` → `hwajin-me.github.io`, set the
GitHub Pages custom domain to `vaultpass.myong.us` (main branch, repository root),
and enable **Enforce HTTPS** once the certificate is ready. Confirm
https://vaultpass.myong.us/privacy/ is public before App Store submission.

Stable direct updates try https://vaultpass.myong.us/update.json first, then the
GitHub release manifest; a missing release manifest falls back once to the API.
GitHub backoff does not block the custom feed. Archive hosts remain restricted to GitHub.
The non-draft release follow-up commit publishes the verified manifest beside the cask.
For drafts, publish the release first, then follow the script's manual copy/commit step.
No initial feed is provided: v1.0.6 was Prizm (`us.myong.prizm`), not VaultPass.
