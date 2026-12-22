# Safari integration checks

Use only synthetic accounts. The login page in `Scripts/safari-login.html` has two unnamed inputs so the browser submits neither value. The test server listens only on IPv4 loopback, disables caching and writes no request log.

## macOS

Review the results of `SafariPageScriptTests`, `SafariSaveTests`, `SafariPerformanceTests` and the popup tests.

The page tests inject the shipping content script into a separate WKWebView script world. A test adapter handles the Safari message transport. The local form test checks recognition, filling, reading for save, and that the submitted data is empty. This does not exercise the installed Safari toolbar or a live server.

## iPhone Simulator

Use a disposable English-language simulator named `VaultPass-Integration-QA` and a signed-out synthetic session. Check the loopback fixture, Safari extension permissions and AutoFill provider selection. Review `SafariWebExtensionTests` and `VaultJourneyTests.testSafariLocalIntegration` separately. Keep fixture certificates off personal devices.

Verify that the UI test actually ran. It skips other simulator names and an unavailable fixture. Inspect the Safari popup, signed-out response, system provider chooser and VaultPass unlock sheet attachments. The test cancels before unlocking. Stop the fixture with Ctrl-C when finished.
