# Changelog

## Unreleased

- AutoFill shares the app's recent searches: with "Sync encrypted activity history" on, the AutoFill
  search field suggests them, and a search that found the login you filled is added to them. The history
  stays encrypted with your vault key; the AutoFill extension reads the app's iCloud key-value store.
- iPhone and iPad can be chosen under Set Up Codes In, and open `otpauth:` links (from a website or Camera):
  the code is added to a login you pick, or to a new one, after you confirm.
- One-time code AutoFill waits for the next code when the current one has under 3 seconds left, so the
  site does not get a code that changed while the page submitted it.
- Fixed: closing the verification code setup sheet could crash on iPhone.
- AutoFill search finds what the app's search finds: web addresses, notes, folders and Korean initial
  consonants, not only names and usernames.
- The AutoFill list no longer shows a "Some logins could not be loaded" banner, and its title and search
  field scroll with the list instead of leaving a band at the top.
- Settings > Sync lists each unreadable item as a row of its own: its type icon, name (or "Unnamed Card"),
  what could not be read, its ID, and Open or Delete beside it. Copy Details is the button by the heading.
- iPhone and iPad: the master password fields of sign-in, unlock and account checks are password fields for
  AutoFill, so a master password saved in Passwords fills with Face ID or Touch ID, also after a reinstall.
- AutoFill: searching in the login picker now finds every login, not only the ones saved for the site or app.
  The matches come first; filling a login that is not saved for this site or app asks first.
- AutoFill in apps: a login can hold an app's ID (Add App for AutoFill… under Websites), and it is offered
  when that app asks, with or without the developer's Team ID prefix. When no login has the app, the picker
  shows the app's ID with a Copy button.
- Wi-Fi: the network name and password are rows of the Wi-Fi card, the QR code is a small tile beside
  its buttons (click for a larger one), and Wi-Fi fields such as `wifi_password` and the `apple_sync_wifi`
  marker no longer repeat under Custom Fields.
- In a narrow detail pane the item's labels move under its icon and title instead of wrapping beside them.
- Address maps: addresses are geocoded, trying the whole address, then its first line, then its postal code
  (each with the country). Korean addresses that Maps opened fine were "not found" before. The map and its
  status take one compact line; clicking the map opens Maps.
- An identity email saved as `{"email_address": …}` by an older 1Password import shows as the address.
- Unreadable items in Settings > Sync now show which item each one is (its name, or its type and the start of its ID)
  and what to do: a partly readable item opens to be fixed; one that cannot be read at all can be deleted for good.
- iPhone and iPad sign-in and lock screens: fields, the account button and every button share one height, width and
  corner shape; Unlock is the only tinted button.
- App Store Connect no longer asks the export compliance questions for each build: the answer is in the apps' Info.plist.
- New in Settings > Security: Never lock keeps the vault open on this device, also after a restart. It is
  off by default and asks first; locking by hand still works, and an organization's timeout policy wins.
- "Sign in with" shows the linked login with its logo, name and account; choosing it opens that login.
- The sections of an item, and the fields in them, can be put in your own order per item type: Change
  Order… under an item, or Settings > Appearance.
- Folders can have their own icon: Change Icon… in a folder's menu. Icons and orders sync with your settings.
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
- Sync problems are in one place, Settings > Sync: offline, failed sync, refused changes, unreadable items,
  iCloud settings and Apple Passwords conflicts, each with what you can do. A red badge on Settings
  (the tab on iPhone and iPad, the gear in the Mac sidebar) says there is something to look at;
  the banners on Home and above the item list are gone.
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
