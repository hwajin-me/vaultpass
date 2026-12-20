import Foundation

/// "Show VaultPass in form fields": whether the Safari extension puts VaultPass's icon and menu in
/// focused sign-in, card and address fields. One option value in the App Group the app and
/// its extensions share (`SharedPreferences`), so the extension reads what the app's settings
/// wrote. Off unless the user turned it on: the icon lets a page's own fields (which a script
/// can focus) start VaultPass, so it is an opt-in, like automatic passkey sign-in.
nonisolated enum SafariInlineMenuPreference {
    /// A new key: the old one ("safari.inlineMenu") was on by default, so its stored absence or
    /// value from before the change must not turn the menu back on.
    static let key = "safari.inlineMenu.optIn"

    static func isEnabled(in store: UserDefaults? = SharedPreferences.store) -> Bool {
        // Absent (never chosen) or unreadable means off.
        store?.object(forKey: key) as? Bool ?? false
    }

    static func setEnabled(_ enabled: Bool, in store: UserDefaults? = SharedPreferences.store) {
        store?.set(enabled, forKey: key)
    }
}

/// "Sign in with passkeys automatically": on the first load of a sign-in page that offers a
/// passkey sign-in, with exactly one passkey for the site in VaultPass, the Safari extension starts
/// that sign-in itself (`SafariPasskeyAutoSignIn`). Off unless the user turned it on: an
/// unasked system sheet is a surprise, so absent or unreadable means off.
nonisolated enum SafariPasskeyAutoSignInPreference {
    static let key = "safari.passkeyAutoSignIn"

    static func isEnabled(in store: UserDefaults? = SharedPreferences.store) -> Bool {
        store?.object(forKey: key) as? Bool ?? false
    }

    static func setEnabled(_ enabled: Bool, in store: UserDefaults? = SharedPreferences.store) {
        store?.set(enabled, forKey: key)
    }
}

/// "Submit forms after filling": after VaultPass filled a complete sign-in form from the popover,
/// the inline menu or ⌘\, the Safari extension presses that form's own submit control once
/// (`vaultpass.submit`; the page script refuses partial fills, several forms or no button). Off
/// unless the user turned it on; absent or unreadable means off.
nonisolated enum SafariAutoSubmitPreference {
    static let key = "safari.autoSubmit"

    static func isEnabled(in store: UserDefaults? = SharedPreferences.store) -> Bool {
        store?.object(forKey: key) as? Bool ?? false
    }

    static func setEnabled(_ enabled: Bool, in store: UserDefaults? = SharedPreferences.store) {
        store?.set(enabled, forKey: key)
    }
}

/// Sites the user answered "Never for This Site" for in the automatic Save/Update prompt. Hosts
/// only (lower-case), in the App Group, bounded; the manual Save Login still works there.
nonisolated enum SafariSaveNeverList {
    static let key = "safari.neverSaveHosts"
    static let capacity = 500

    static func contains(_ host: String, in store: UserDefaults? = SharedPreferences.store) -> Bool {
        hosts(in: store).contains(host.lowercased())
    }

    static func hosts(in store: UserDefaults? = SharedPreferences.store) -> [String] {
        Array((store?.stringArray(forKey: key) ?? []).prefix(capacity))
    }

    /// Newest last; the oldest entries go once `capacity` is reached.
    static func add(_ host: String, in store: UserDefaults? = SharedPreferences.store) {
        let host = host.lowercased()
        guard !host.isEmpty, host.utf8.count <= 253, let store else { return }
        var list = hosts(in: store).filter { $0 != host }
        list.append(host)
        store.set(Array(list.suffix(capacity)), forKey: key)
    }

    static func remove(_ host: String, in store: UserDefaults? = SharedPreferences.store) {
        store?.set(hosts(in: store).filter { $0 != host.lowercased() }, forKey: key)
    }
}
