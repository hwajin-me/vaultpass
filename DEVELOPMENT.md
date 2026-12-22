# VaultPass architecture and testing

For installation, see [Get started](README.md#get-started). Read the [project principles](CONSTITUTION.md) before changing shared behavior.

## Where to make a change

| Area | Responsibility |
| --- | --- |
| `VaultPass/Domain` | Vault entities, repository contracts and rules shared by the apps |
| `VaultPass/Data` | Server requests, encryption, persistence and search |
| `VaultPass/App` and `VaultPass/Presentation` | Mac lifecycle, navigation, item editors and settings |
| `VaultPassiOS/Views` | iPhone and iPad navigation, sheets and item details |
| `CredentialProvider` and `SafariExtension` in each platform directory | System AutoFill and Safari integration |
| `LocalPackages/Argon2Swift` | Vendored password derivation dependency |

Keep platform state in the UI layer. Have views call use cases through domain contracts. Keep cryptographic operations in the data layer and follow the [security model](SECURITY.md).

## Verification

- Pair a shared behavior change with a focused test in `VaultPass/VaultPassTests`. Check both platform clients when a shared model changes.
- Exercise Mac navigation in `VaultPass/UITests` and touch workflows in `VaultPassiOS/UITests`. Verify keyboard focus, VoiceOver labels and compact layouts.
- Use the in-memory sample vault for screenshots. Check that the app, account switcher, notifications and status bar disclose no personal information.
- For search changes, check name-only matching for certificate, SSH key and API credential records with hidden fields both enabled and disabled.
- Distinguish simulator results from device checks for biometrics, AutoFill, passkeys and iCloud. See [Safari checks](docs/SAFARI_QA.md) and the [dated platform audit](docs/PLATFORM_AUDIT.md).

## Distribution

The Mac download and Homebrew cask reference the same signed, notarized ZIP. The App Store configuration delegates updates to Apple. TestFlight invitations provide access to beta versions. TestFlight processing, tester availability and App Review are separate milestones.

[Release checklist](docs/APP_STORE.md) · [Cloud verification](docs/XCODE_CLOUD.md) · [Contributing](CONTRIBUTING.md)
