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

## SwiftUI previews

Open `VaultPass.xcworkspace` and choose `VaultPass-Canvas` on My Mac or
`VaultPass-iOS` on an iPhone simulator. The Mac preview scheme uses a separate
bundle identifier, local signing and isolated sample storage. It needs no device registration. Open a view file,
choose **Editor → Canvas**, then select a named preview. Use Live mode for interaction.
For a side-by-side workflow, pin a preview while editing its child view.

Start in `VaultPass/App/CanvasPreview.swift` to switch between sample items and
toggle Edit. The second gallery combines Korean locale, dark appearance and large
text. Edit the shared examples in `ReviewDemoStore.samples()` or the Canvas-only
SSH example in `CanvasData.samples`. Use fictional values only.

Keep a small `#if DEBUG` preview beside each view. Prefer direct initializers for
leaf controls. Use `CanvasPreview` for injected dependencies and opt into
`CanvasPreview(seed: true)` only for repository-backed screens. The host uses an
isolated app container. Preview callbacks for external actions should be inert.
Run `python3 Scripts/check-previews.py` to find view files without a preview.
This checks declarations. Inspect the rendered states separately in Canvas.

## Verification

- Pair a shared behavior change with a focused test in `VaultPass/VaultPassTests`. Check both platform clients when a shared model changes.
- Exercise Mac navigation in `VaultPass/UITests` and touch workflows in `VaultPassiOS/UITests`. Verify keyboard focus, VoiceOver labels and compact layouts.
- Use the in-memory sample vault for screenshots. Check that the app, account switcher, notifications and status bar disclose no personal information.
- For search changes, check name-only matching for certificate, SSH key and API credential records with hidden fields both enabled and disabled.
- Distinguish simulator results from device checks for biometrics, AutoFill, passkeys and iCloud. See [Safari checks](docs/SAFARI_QA.md) and the [dated platform audit](docs/PLATFORM_AUDIT.md).

## Distribution

The Mac download and Homebrew cask reference the same signed, notarized ZIP. The App Store configuration delegates updates to Apple. TestFlight invitations provide access to beta versions. TestFlight processing, tester availability and App Review are separate milestones.

[Release checklist](docs/APP_STORE.md) · [Cloud verification](docs/XCODE_CLOUD.md) · [Contributing](CONTRIBUTING.md)
