# Changelog

## 1.0.23

- Keep folder moves and passkey removal in order with other edits to the same item. Wait for offline cache writes before clearing all accounts.
- Stop pending Safari retries when the vault locks. Respect Reduce Motion in iPhone and iPad selection mode and when navigating Mac Safari results.
- Improve import review, Safari search and settings sync.

## 1.0.22

- Fix a Mac crash on the lock screen when Touch ID started again while the window was animating.
- Fix passkeys created with AutoFill being lost when VaultPass locked, or synced another account, before they were uploaded.
- Retry an AutoFill passkey upload at once when the item changed on the server. A damaged pending record can be discarded.
- Fix the vault staying read-only after a sync when another item was selected meanwhile. A Send or share being filled in no longer closes during a sync.
- Fix a favorite or folder change undone on another device still showing here.
- Marking an item as a favorite from a menu no longer switches to that item. View menu shortcuts no longer discard an open editor.
- Merging items keeps the master password re-prompt.
- Attachment uploads stop when the vault locks. Uploads require HTTPS and are not redirected to another server.
- The checks for weaker password protection and changed organization keys stay in place after the last account signs out.
- Damaged organization keys from a server no longer crash the app, and Touch ID setup is safe during a lock or account switch.

## 1.0.21

- Add App Password, Gender and Bank Account custom fields. API Key is now in the main Add Field menu.
- Set password length, numbers and special characters from Settings > Generator. Random word usernames can include a special character.
- iPhone Safari extension: an unlock that cannot list anything now says so instead of showing the Unlock button again.
- Tidier sync settings: explanations sit under their switches.

## 1.0.20

- Add Host, HostName, User, Port and IdentityFile to an SSH key, or import them from an SSH config file. Copy the generated Host entry or save it as a file for `Include`.
- Import SSH keys from OpenSSH, PEM, P8, P12 and PFX files (Ed25519, ECDSA and RSA). Export them as OpenSSH, PEM, P8 or PUB. RSA keys stored in OpenSSH format export only in that format.
- Export stored certificate files as they were imported, or as PEM, CRT, CER, P8 or OpenSSH. P12 files open with their password, which is not saved.

## 1.0.16

- Create organizations from the Mac sidebar and open the web vault’s deletion settings as an owner. Empty organizations no longer show a redundant collection row.
- Find the add buttons beside their sidebar headings. Progress updates no longer move the sidebar.
- See both actions in the empty Codes view, even in a narrow window.
- Start VaultPass in the background at login and see a clearer account and server summary in Settings.
- Resize large vaults more smoothly.

## 1.0.15

- Press and hold the new two-key VaultPass icon on iPhone or iPad to create a password, search the vault or view verification codes.
- Compact Safari menus and fill a single eligible login directly when you tap the field icon. Keep the picker for multiple matches.
- Make Trash notices easier to read and hide passkey actions on deleted items.
- Show the website below the passkey setup button and skip imported UUIDs.
- Animate custom field sections and respect Reduce Motion.

## 1.0.14

- Rename folders and collections from the actions menu on iPhone and iPad. Collection deletion asks for confirmation.
- Edit the full folder or collection name in a Mac dialog. Each organization now has its own menu, separate from its collections.

## 1.0.13

- Check the central update feed even when beta updates are enabled.

## 1.0.20

## 1.0.12

- Move selected items to Trash or delete them permanently in one request on supported servers. If the result is uncertain, VaultPass attempts to sync before you retry.
- Keep the Mac account and sync controls below the scrolling sidebar and improve the contrast of folder action buttons.
- Give Trash and Archive notices rounded backgrounds and consistent spacing above the item title.

## 1.0.10

- Refresh Mac, iPhone and iPad screenshots and document installation through GitHub Releases, Homebrew and TestFlight.
- Clarify how to find certificate and key records. App functionality is unchanged from 1.0.9.

## 1.0.9

- Store PEM, DER, CER, CRT, CSR, P8, P12 and PFX files up to 32 KiB as encrypted Secure Notes. Inspect file details and X.509 metadata. To replace a file in VaultPass, delete the record and register a new one.
- Search certificates, SSH keys and API credentials by name. Their contents stay out of search even when hidden-field search is enabled.

- Edit: "Sign in with" sits beside the username and password, and opens a searchable list of every login. Related items
  use the same list, where several can be checked at once.
- Edit: the icon editor, password generator and country lists are redesigned. On iPhone they fill their sheet and have a
  title and a close button. Icons can also come from Photos.
- Edit: phone numbers show the country's flag, and typing +82 chooses the country by itself.
- Edit: dates start with Add Date and can be cleared, instead of a switch. Currencies have a searchable list.
- Fields VaultPass keeps for itself show a proper name, never "vaultpass:…". "Prefer on this site" no longer adds a
  visible custom field.
- iPhone: the Send, Move to Organization, attachment, large type and Wi-Fi code sheets fit the screen.
- Fixed: choosing an icon while editing could undo changes made to custom fields since the editor opened.
- Import: a progress view shows the whole import and every item, can be stopped, and returns to the first screen when
  everything went well. Problems stay on screen until you have read them.
- Import: Replace deletes the item you already have for good and puts the imported one in its place. The old item is
  deleted only after the new one is complete, and links to it move along. Shared items are never replaced.
- Import: the preview shows an item in the same detail view it will have in your vault.
- iPhone and iPad: with Never lock on, the app switcher shows the open vault instead of a cover.
- New app icon: a vault with a keyhole. The Safari toolbar shows the same shape.
- Import: a duplicate can overwrite the item you already have, one by one or all at once. Every item has a
  preview that lists each difference, and you choose field by field what is overwritten. Nothing is removed unless
  you ask for it, and an item that changed after the review is not overwritten.
- Import: password files (CSV) from more apps are recognised by their column headers, and a column VaultPass does
  not know becomes a custom field instead of being dropped. A custom icon from 1Password becomes the item's icon.
  Links between items in a Bitwarden file made by VaultPass are kept.
- Import: every 1Password field type keeps its type (text, password, PIN, date, address, card, menu, one-time code and
  more), and a type VaultPass does not know is kept as hidden text. Card types, Wi-Fi security, account types and countries
  arrive as names instead of 1Password's internal codes, outdoor licenses become ID cards, and websites of items that are
  not logins are kept. Fields received directly from another app keep their type and section.
- Demo: sorting, filters, generator options and other choices made in the demo no longer change your own settings.
- Mac: 1Password import (.1pux) now brings attached files and documents, "Sign in with" links, related items
  and website labels, and archives archived items where the server supports it. 1Password leaves passkeys out
  of export files; move those with the new import on iPhone and iPad.
- iPhone and iPad: receive passwords and passkeys directly from 1Password, Apple Passwords and other apps that
  export to another app (Settings, Import from Another App). A passkey for a login you already have is added to it
  after you confirm.
- Icons keep their full quality and no longer disappear: the original image is kept encrypted outside the
  system's cache folder, an old icon stays until a new one has arrived, and failed downloads are tried again.
- "Sign in with" opens the login it names instead of copying the account.

- Mac: picking an item answers at once. The list highlights the row and the detail pane shows a loading
  spinner while the item's details are built, and quick successive picks while scrolling build only the
  last one.
- Mac: the empty search field no longer lists recent searches and recently viewed items unless you turn
  on Settings ▸ General ▸ Search ▸ "Suggest recent searches and items".

- AutoFill without verification (opt-in, Settings): while VaultPass is unlocked, verification codes,
  passwords, passkeys and (iPhone) the Safari extension can fill without Touch ID, Face ID or the master
  password, each chosen separately. It ends when VaultPass locks, quits or signs out; items that ask for
  the master password again, saving and creating passkeys always ask; passkeys filled this way report no
  user verification, and sites that require it still get the prompt.
- Mac: the search field has the cursor when VaultPass opens and whenever it comes to the front.
- Item list and sidebar: steadier scrolling (fixed row heights, no redraw for an unchanged list, the
  sidebar's "…" button no longer resizes rows), and Sends no longer add and remove rows while loading.
- Icons: the icon row in the editor reads "Automatic" with its detail underneath; a missing custom icon
  falls back to the letter tile instead of a bare key; the paperclip in the list ignores the icon file.
- Safari (Mac): the search field takes typing as soon as results arrive and ⌘F returns to it; rows keep
  one secondary line (a passkey shows as a symbol); the eye has a larger click target; "Save Login from
  Page…" says what it does.
- Safari (iPhone): the Code button has a full-size tap target; an empty or failed list shows a clear panel.

- 1Password import: phone, email, website, date, month/year, address, card number,
  password and one-time password fields keep their type, so they show and edit as such (formatted,
  validated, with their own controls) instead of as plain text.
- Login detail: a login preferred for AutoFill says so under its websites (with the priority when it is
  not 1) instead of listing the raw priority field.

- iPhone and iPad: recent searches are compact chips instead of tall buttons.
- Item editor: the header shows the item's own icon (website icon or monogram), not a generic symbol;
  the password strength verdict sits next to its symbol.
- Sign in with (editor): one chosen login or provider, shown with its logo and account, and a search that
  finds logins and providers; imported 1Password "sign in with" fields no longer show as custom fields
  and give way to the new choice.
- Sign in with (detail): the row lines up with Username and Password and uses a list-sized logo.
- Review round: removing or replacing Sign in with deletes only the imported provider and account
  fields, never other fields of their section; recent-search chips and the remove button keep 44-point
  tap targets; VoiceOver names each choice with its account and announces the change.

- Mac Safari AutoFill sheet: it has a Cancel button (also Esc) and a search field again; the sheet has
  no toolbar, so both were missing and the sheet could not be closed. The field takes typing at once and
  recent searches show under it.
- Passkeys: a passkey saved with a different spelling of the same site (capital letters, a trailing dot
  or slash, a scheme) is offered and used; a request for a site with none names that site.
- Unlock: the vault is decrypted on all cores.
- Lists: names starting with an accented letter file under the plain letter ("É" under "E"), Korean under
  the initial consonant, Japanese under the kana row; sections follow the sort order.
- A date-sorted list rebuilds after midnight instead of keeping "Today" and "Yesterday".
- AutoFill and offline use see an edit about 15 seconds later: an edit triggers an early sync, which
  rewrites the offline copy. AutoFill no longer decodes folders, collections and policies it never uses.
- Verification codes: a test wait could hang after a retried pass.
- A sidebar switch no longer lets the previous pane's search land.
- Review round: decryption leaves a core to the interface and stops at once on lock; a sync that meets an
  edit stops before decrypting, and no longer leaves a vault opened offline stuck read-only; Sends no
  longer reload after every sync; list letters cost nothing extra for plain names and decomposed Korean
  files with composed Korean.
- Mac sidebar: it no longer changes size and contents after each sync. A selected item made the vault
  read-only for a moment, which emptied Sends without loading them again; a reload also swapped
  "No Sends" for "Loading Sends…" and back.
- An edit, delete or new item saved while a sync is running is no longer undone by that sync: it starts
  over to include the change.
- Search: a search interrupted by a sync or an edit runs again instead of leaving the earlier results;
  iPhone and iPad hidden-field search waits for typing to pause instead of scanning every password per
  keystroke; date-sorted lists format each month once; edits no longer copy a whole sidebar list.
- AutoFill: the vault is decoded off the main thread after Face ID; a search is not kept when nothing
  was filled. Mac Safari: frame and sign-in snapshots decode off the main thread; an open popover's
  rows keep their fill permission on sites with many logins; the in-page list is forgotten on lock.
- Review round (red team, peer, UI, crash points):
  - "Set Up Passkey" names the website it opens ("Set Up Passkey on example.com…"), opens https sites
    only, explains what happens (also to VoiceOver) and says why when it cannot proceed.
  - A search that looks like a card or account number is not kept.
  - A Base64 or JWT value over 16 KB gets no decoded form, so a huge value in a shared item cannot stall
    the detail view; the decoded row no longer flashes empty before it fills in.
  - Synced history: a damaged record from this device no longer stops history for good (it continues
    under a new record name and keeps what it had); records dated in the future or impossible times are
    refused; old devices' records are removed only when this device's clock is plausible, and only after
    their entries are saved; failures are logged.
  - The icon cache cannot be recreated by a download that finishes during sign-out; disk writes no
    longer hold up icon lookups.
  - Two crash points fixed: an impossible timestamp in a synced record, and a server listing one
    attachment twice when sharing an item.
  - iPhone and iPad: section header buttons and recent-search labels have 44-point tap targets; empty
    card and identity values no longer show as blank rows; the AutoFill picker keeps the same 200
    searches as the app.
- Search keeps your last 200 searches, always (on by default; Settings can still turn it off), encrypted
  and synced across your devices through iCloud. On iPhone and iPad the 10 newest show as labels under
  Search: tap one to search again, long-press to remove it; "All Searches" lists the rest. The Mac's
  search suggestions show the 10 newest. A device on an older build no longer cuts the synced history
  back to ten, records of devices unused for 180 days are removed so iCloud's 1 MB does not fill up, and
  long searches still fit their encrypted record.
- iPhone and iPad: custom fields no longer show a blank row with a separator under each field (the
  decoded-value row now appears only for Base64 and JWT values that decode).
- "Set Up Passkey…" shows for every login without a passkey that has a website, not only where VaultPass
  already knew of a passkey for the site. It now works: with VaultPass turned on in AutoFill & Passwords
  it opens the login's website, where the site's own "add a passkey" asks VaultPass to save it;
  otherwise it opens VaultPass's entry in AutoFill & Passwords.
- List icons are kept in an encrypted cache on disk (AES-GCM, key in the Keychain, file names that do not
  reveal the site), so they show right after unlock instead of downloading again on every launch; iPhone
  and iPad also load every list icon in the background after unlock and sync. Sign-out deletes the cache.
- API key and JWT custom fields stay masked even when another app saved them as plain text.
- A decoded JWT shows "Expired" once it has expired, not only when the item was opened.
- Format checks no longer accept a value with a trailing line break (for example a pasted MAC address).
- iPhone and iPad Codes: a new code redraws only its own row, and pulling down Control Center or a Face ID
  prompt no longer blanks every code and regenerates them all.
- iPhone and iPad Safari in-field menu: it no longer measures the page on every frame while a field has
  focus (battery on heavy pages); a failure or confirm menu no longer stays on the page after you leave
  the field; a list that arrives late no longer appears under another field; fields inside web
  components keep their icon; a request that never answers stops after 90 seconds; a list that cannot
  open says so instead of "could not fill"; a fill no longer fails while another tap in the tab waits on
  Face ID, or for 10 seconds after the page reloaded mid-fill.
- iPhone and iPad Safari: the VaultPass sheet is redesigned as a compact native list (system colours in
  light and dark, no gradient): tap a login to fill it; logins with a one-time code have a small Code
  button.
- iPhone and iPad AutoFill: the login picker has an inline title, the search field at the top, and
  suggested logins listed apart from the other logins.
- iPhone and iPad: one-time code rings show the seconds left, as on the Mac.
- iPhone and iPad: Settings > Passwords and Secrets > "Show VaultPass in the app switcher" (off by default)
  shows the open vault in the app switcher instead of a cover. Sign-in screens stay covered.
- The password generator shows the result first, large and colour-coded (digits blue, symbols orange),
  with a coloured strength bar, a Password/Passphrase switch and the options grouped in a card. The value
  shows every character at any text size, and a new value gets the full time before it hides again.
- Codes list: a refresh no longer re-applies an unchanged selection, which could scroll the list back to
  the selected code.
- A login's "Sign in with" now shows in its Credentials card under the username and password, with the
  provider's logo, its name and the account, as 1Password shows it. This covers VaultPass's own link to
  another login and "sign in with" sections imported from 1Password, which no longer show as a separate
  custom field section. Clicking an imported one copies the account; a linked login's password stays
  copyable under its row.
- The "Copied" notice is larger.
- iPhone and iPad: choosing a login in the in-field menu could end in "VaultPass could not fill this
  page" (for example on sign-ins that offer a passkey first), because Safari dropped VaultPass's
  questions to the page while the menu waited for the fill. The menu now asks the page itself. A tap
  after Face ID's session has closed asks for Face ID again instead of failing. The menu is also
  smaller and follows dark mode: a dark or white card with a thin border and soft shadow, 15-point
  names and 13-point usernames, and a small key, card or person icon on each row.
- The Mac sidebar and item list no longer redraw on every click, keystroke or copy elsewhere in the
  window, which made selecting items, scrolling and resizing slower.
- New custom field types: Base64 (shows the decoded text on request), UUID (with Generate), Japanese
  Calendar Date (type 2024-05-01, 令和6年5月1日 or R6.5.1; saved as 2024-05-01 and shown in the era, e.g.
  令和6年5月1日), API Key (hidden; names the likely provider from its prefix, such as OpenAI, Anthropic,
  GitHub, AWS or Stripe), Hex String, JWT (hidden; shows the header and claims on request, signature not
  verified), IP Address (IPv4/IPv6), MAC Address, IBAN (mod-97 check, shown in groups of four), ISBN
  (ISBN-10/13 check digit), JSON (shown indented) and Unix Timestamp (shown as a date). Machine values use a
  fixed-width font. Values are still saved as ordinary text, so other Bitwarden apps show them as typed;
  a value that doesn't fit its type gets a warning and is saved as typed. Numbers show with your
  region's digit grouping (1,234,567.89); Copy gives the number as saved.
- "Show VaultPass in form fields" is now off by default (Settings > Safari on the Mac, Settings > Safari
  Extension on iPhone and iPad), because a page can focus its own fields to make the icon appear. Turn it on
  to keep using it; ⌘\ and the toolbar button work either way.
- iPhone and iPad: with that setting on, Safari shows VaultPass's icon in sign-in fields; tap it, confirm
  with Face ID and choose one of the site's logins. Safari asks which websites VaultPass may use.
- The in-field menu now fills more than logins, on the Mac and on iPhone and iPad: cards, addresses and
  other identity details (name, phone, birthday), e-mail-only fields (your logins and identities), and
  passport, driver's licence, Social Security and resident registration (주민등록번호) numbers. A card or
  an ID number fills only after a second choice in the menu that names the item and the site. Passkeys
  stay as before: the Mac menu offers the site's passkey first; iPhone and iPad use the system passkey sheet.
- The in-field menu tells sign-up forms from sign-in forms (by the submit button, the form and its
  fields): on a sign-up it offers your identities for the e-mail and personal details and a new password,
  never a saved login; on a sign-in, the site's logins. It also recognises fields by their labels and in
  Korean, Japanese and German, and no longer shows a login icon in coupon, captcha, PIN, quantity or
  "confirm e-mail" boxes.
- iPhone and iPad: sign-ins that ask for the password on a second page work as on the Mac. After you fill
  the user name, the next page's password box is filled with the same login (same site, within two
  minutes, while Face ID's session is still open); otherwise that login is first in the list.
- iPhone and iPad: the in-field menu stays above the keyboard and Safari's bars (above the field, or
  scrolling, when there is little room), so its rows and the card or ID confirmation can be tapped; a
  fill no longer fails when Safari drops the page's first answer; and a slow first question to VaultPass
  no longer turns the menu off for the rest of the page (on the Mac too).
- Mac AutoFill asks for Touch ID as soon as it opens; the master password is offered only after that
  prompt is dismissed or when Touch ID is unavailable, in a clearer unlock screen.
- Safari popover: a solid background instead of see-through glass, a wider and taller list, the Fill menu
  aligned with its label, and logins saved without a name shown by their website.
- Item editor: a line under the header so scrolled cards no longer look like an empty field, no scroller
  beside the cards, and Item Metadata as labelled rows (Tags, Sign in with, Link a login, Icon, Related items).
- Search finds names from an abbreviation ("apl" → Apple, "gthb" → GitHub), listed after exact matches.
- ⌘F moves the cursor into the search field, also when search is already open.
- Click anywhere in a field row to copy it (Mac), its label included; notes still select text. A hidden
  value (password, hidden field) can be dragged into another app again.
- Click a custom field section's title to collapse or expand it, as its chevron does.
- Item labels (folder and others) are flat capsules, no glass.
- Move to Organization explains in a compact window when none of your organizations takes items.
- The selected item is no longer re-applied after a refresh when nothing changed, which could scroll the
  list (Codes) back to it.
- Icons no longer flicker while scrolling: an icon already loaded shows in the row's first frame, and
  website icons load in the background after unlock (kept in memory only, never on disk).
- Long item names use a smaller, two-line title in the detail header.
- Fixed: Settings > Import & Export stayed disabled after the vault became writable.
- The sidebar no longer changes height during a sync, and the Settings Sync row no longer redraws its icon.
- Safari's toolbar button no longer shows a count.
- iPhone and iPad AutoFill settings explain the suggestions above the keyboard.
- Fixed: AutoFill's search only ever looked through the logins saved for the site or app; the extension
  now also lists the other logins (name, username and addresses only) so the search finds them. Their
  password is read only after you pick one and confirm.
- Logins saved as `http://` (common after an import) fill the site's `https://` page again; a login
  saved as `https://` still never fills an `http://` page.
- One-time code and passkey requests from apps match logins by the app's ID, as password requests do.
- Passkeys: a site that sends no algorithm list can create one; a new login made for a passkey gets the
  account name as its username; VoiceOver says "Add passkey to" instead of "Fill" while creating one.
- Recent searches: AutoFill shows them as soon as it opens, records a search only once a login was
  filled, and neither AutoFill nor the app keeps a search that looks like a pasted password or token.
- Fixed: one unreadable history record from another device stopped this device's history until restart.
- Fixed: adding or removing an attachment of a partly readable item hid its other attachments until the
  next sync.
- Signing out an account now waits for an AutoFill write in progress, so its offline copy cannot reappear.
- A one-time code copied from an item's menu is dropped if the vault locks while it is being read.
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
