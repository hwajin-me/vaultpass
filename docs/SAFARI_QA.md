# Safari integration checks

Use only synthetic accounts. The login page in `Scripts/safari-login.html` has two unnamed inputs so the browser submits neither value. The test server listens only on IPv4 loopback, disables caching and writes no request log.

## macOS

Run from the repository root on a Mac with Xcode and the project's signing settings.

```sh
xcodebuild test -project VaultPass/VaultPass.xcodeproj -scheme VaultPass \
  -destination platform=macOS -parallel-testing-enabled NO \
  -only-testing:VaultPassTests/SafariPageScriptTests \
  -only-testing:VaultPassTests/SafariSaveTests \
  -only-testing:VaultPassTests/SafariPerformanceTests
node --test VaultPassiOS/Tests/PopupTests.cjs
```

The page tests inject the shipping content script into a separate WKWebView script world. A test adapter handles the Safari message transport. The local form test checks recognition, filling, reading for save, and that the submitted data is empty. This does not exercise the installed Safari toolbar or a live server.

## iPhone Simulator

Use an empty, disposable English-language simulator named `VaultPass-Integration-QA`. Install the debug iOS app, enable VaultPass in Safari Extensions, and enable both Passwords and VaultPass under Settings → General → AutoFill & Passwords. Leave the vault signed out. Trust a short-lived certificate for 127.0.0.1 on that simulator only. Keep the key outside the repository and never install it on the Mac or a personal device.

```sh
python3 Scripts/safari-qa.py "$QA_CERT" "$QA_KEY"
```

In a separate terminal, run the following command with the simulator UDID.

```sh
xcodebuild test -project VaultPass/VaultPass.xcodeproj -scheme VaultPass-iOS \
  -destination "platform=iOS Simulator,id=$QA_UDID" -parallel-testing-enabled NO \
  -only-testing:VaultPassTests-iOS/SafariWebExtensionTests \
  -only-testing:VaultPassUITests-iOS/VaultJourneyTests/testSafariLocalIntegration
```

Verify that the UI test actually ran. It skips other simulator names and an unavailable fixture. Inspect the Safari popup, signed-out response, system provider chooser and VaultPass unlock sheet attachments. The test cancels before unlocking. Stop the fixture with Ctrl-C when finished.
