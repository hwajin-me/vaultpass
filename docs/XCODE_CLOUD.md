# Cloud verification

VaultPass shares one App Store Connect record across Mac, iPhone and iPad. Confirm the source revision and platform in each workflow result.

| Platform | Scheme | Evidence to retain |
| --- | --- | --- |
| macOS | `VaultPass` | Mac tests, extension validation, absence of the direct updater |
| iOS and iPadOS | `VaultPass-iOS` | Phone and tablet journeys, extension validation, device-only gaps |

Check that test suites actually ran. A skipped simulator journey leaves its scenario unverified. Compare the archive version and build number with the intended TestFlight train. See the [distribution checklist](APP_STORE.md) before making a build available to testers.
