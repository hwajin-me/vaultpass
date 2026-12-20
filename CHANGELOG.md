# Changelog

## Unreleased

- VaultPass can be chosen in System Settings > AutoFill & Passwords > Set Up Codes In: opening a
  setup link (`otpauth:`) asks which login gets the code, or creates one. Nothing is saved, and no
  existing code is replaced, before you confirm.
- Fix: the app could open two main windows; there is now always one.
- Fix: crash when Safari answered about the VaultPass extension.
- Fix: scrolling the Codes list was slow in large vaults; each row now updates on its own.
- Fix: Touch ID stayed off on the lock screen when it appeared while the Mac was asleep, its lid
  closed or VaultPass in the background; it is armed again as soon as it can be used.
- Fix: a custom icon whose download failed once, or whose attachment got a new ID, was not shown.
- Cards without a custom icon show the issuer's icon when their name contains a known issuer, else the card network. The
  icon comes from your server's icon service, which is asked only for the issuer's public site.
- The Safari extension on iPhone and iPad has a Liquid Glass look: translucent rows and buttons under a
  bar that blurs what scrolls beneath it, opaque with Increase Contrast. The menu in
  web page fields on the Mac is clearer, too.
- Safari extension hardening: simulated submit, click and key events no longer count as a login you
  submitted; on iPhone and iPad the login is matched to the page's address again right before filling,
  and the page script no longer keeps a submitted password or takes ⌘\ from the page.
- The lock and sign-in screens use fields and buttons of one size and shape; Try Demo is also on
  the lock screen, in the Help menu and in Settings on iPhone and iPad. Smaller gaps above an item's title and between list groups.

- Serve the privacy policy and stable update feed on vaultpass.myong.us with GitHub fallback.

- Add a Privacy Policy link to About on macOS and iOS.

- Prizm is now VaultPass: new name, bundle identifier us.myong.vaultpass and repository; sign in again after installing.

- Stable update checks use a quota-free release CDN feed, with compatibility for older releases.

- Fix: deleting an attachment, or creating, renaming or deleting a folder or collection, while
  switching accounts could send the change with the other account's session or update its cache.
- Fix: a Send's text stayed in memory after it was created, closed or the vault locked, and
  details that arrived after a lock refilled it; a list loaded before a delete could bring the
  Send back.
- Fix: two folders with the same name showed as one in the sidebar.
- Fix: renaming a custom field name by letter case only was accepted but could not be saved.
- The item list fades under the toolbar, and its section letters scroll with their rows.
- Faster Safari page reading on pages with many web components.

- Add Prizm for iPhone and iPad (`PrizmiOS/`, iOS 26): Home with favorites and categories, item
  lists, codes, search, Security Check, editor, Sends, generator, several accounts, Face ID, and
  passwords, passkeys and one-time codes through iOS AutoFill. Non-secret settings sync with the
  Mac through iCloud; the vault itself syncs only with your server.

- Add verification codes: a login with a TOTP seed now shows its current one-time code and a
  countdown in the item, and a new "Codes" sidebar entry lists every item that has
  one. Supports base32 secrets and `otpauth://totp` links (SHA-1, SHA-256, SHA-512; 6 to 8 digits).
- **Changed**: "Copy Code" (⌃⌘C) now copies the current generated code instead of the raw TOTP
  seed, and the raw seed can no longer be copied.
- Fix a crash when locking the vault (including sleep and screen lock) by using
  the actual index ranges when zeroing sliced organization and vault key buffers.
