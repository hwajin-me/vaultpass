# VaultPass on Xcode Cloud

Use the shared project `VaultPass/VaultPass.xcodeproj` on `main`. Both platforms belong to the same App Store Connect app, `us.myong.vaultpass`. Open the project in Xcode, select the VaultPass product in the Cloud navigator, and connect only the `hwajin-me/vaultpass` repository. Check existing workflows before creating another one.

## Suggested workflows

| Name | Shared scheme | Actions | Start condition |
|---|---|---|---|
| VaultPass iOS | VaultPass-iOS | Test on iPhone Simulator, then Archive for iOS | Manual while validating |
| VaultPass macOS | VaultPass | Test on macOS, then Archive for macOS | Manual while validating |

Use automatic signing and a supported Xcode version matching the project. Check the next build number against both TestFlight build histories before distribution. On the first build, confirm the revision, test counts and embedded Safari and AutoFill extensions. Enable TestFlight internal distribution only after both archives validate. Keep the existing GitHub Actions checks in mind when choosing automatic triggers.

## Checkout behavior

Xcode Cloud runs `VaultPass/ci_scripts/ci_post_clone.sh` alongside the project. It checks the local Argon2Swift package and creates an ignored LocalConfig.xcconfig in the temporary checkout. Signing.xcconfig includes it. Only macOS Release receives the APP_STORE compilation condition that excludes the standalone updater. A second run in an already prepared checkout accepts the file it wrote; any other existing LocalConfig.xcconfig is never overwritten, and each failed check names what is missing in the log.

The script does not grant repository access, create a workflow or submit a build to TestFlight. The first workflow needs an authorized connection in [Xcode Cloud](https://developer.apple.com/documentation/xcode/configuring-your-first-xcode-cloud-workflow/).
