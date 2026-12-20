import Foundation

/// An explicit allowlist; never accept arbitrary UserDefaults or account dictionaries.
nonisolated struct AppSettings: Codable, Equatable, Sendable {
    enum Appearance: String, Codable, CaseIterable, Sendable {
        case system, light, dark
    }
    var serverURL: String = ""
    var accountEmail: String = ""
    var apiURL: String = ""
    var identityURL: String = ""
    var iconsURL: String = ""
    var appearance: Appearance = .system

    var biometricUnlockPreferred: Bool = false
    var pwgenMode: String = "password"
    var pwgenLength: Int = 16
    var pwgenIncludeUppercase: Bool = true
    var pwgenIncludeLowercase: Bool = true
    var pwgenIncludeDigits: Bool = true
    var pwgenIncludeSymbols: Bool = true
    var pwgenAvoidAmbiguous: Bool = false
    var pwgenWordCount: Int = 6
    var pwgenSeparator: String = "-"
    var pwgenCapitalize: Bool = false
    var pwgenIncludeNumber: Bool = false
    var schemaVersion: Int = 2
    var hideDockIcon: Bool = false
    var hideMenuBarIcon: Bool = false
    var launchAtLogin: Bool = false
    var revealTimeout: Double = 30
    var lockTimeout: Double = 300
    var syncInterval: Double = 300
    /// "Passwords and secrets: Always shown". Re-prompt items stay hidden regardless.
    var revealSecretsByDefault: Bool = false
    /// Check GitHub releases once a day.
    var automaticUpdateChecks: Bool = true
    /// Global Quick Access shortcut (Carbon virtual key code and modifier mask).
    var quickAccessShortcutEnabled: Bool = true
    var quickAccessKeyCode: Int = HotKeyShortcut.defaultShortcut.keyCode
    var quickAccessModifiers: Int = HotKeyShortcut.defaultShortcut.modifiers
    /// Clear a copied secret from the clipboard after `clipboardClearSeconds`, and on lock,
    /// sign-out and quit. Off leaves it for other apps to read until something else is copied.
    var clearClipboardAutomatically: Bool = true
    var clipboardClearSeconds: Double = 30
    /// Vault list sort and filter (raw values of the Presentation enums ItemListSort and
    /// ItemListFilter; an unknown value falls back to the default where it is read).
    var vaultSortField: String = "name"
    var vaultSortDescending: Bool = false
    var vaultListFilter: String = "all"
    /// Keep local change history of edited items.
    var itemHistoryEnabled: Bool = true
    /// Custom fields that drive Sign in with, Icon, Related Items, item types and expiry.
    var fieldIntegrations = FieldIntegrationSettings()
    /// AutoFill: how logins for a site are ordered.
    var loginOrder: LoginOrder = .bestMatch
    /// Settings > Appearance (raw values of the Presentation enums InterfaceSize, ListDensity
    /// and AppTheme). The defaults look exactly like VaultPass before these settings existed.
    var interfaceSize: String = "default"
    var listDensity: String = "default"
    var theme: String = "system"
    var passkeyAliases: [String: PasskeyAlias] = [:]
    /// Order of the item detail sections and fields (fixed names only, see `DetailLayout`).
    var detailOrders: [String: [String]] = [:]
    /// SF Symbol names keyed by folder ID, see `FolderIcons`.
    var folderIcons: [String: String] = [:]
    var detailCardStyle: String = "system"
    var detailCardAccent: String = "blue"
    /// Settings > Appearance > Sidebar: categories left out of the sidebar
    /// (`HiddenSidebarCategories` keys). Their items stay in All Items and search.
    var hiddenSidebarCategories: Set<String> {
        get { Set(hiddenSidebarCategoryList) }
        set { hiddenSidebarCategoryList = newValue.sorted() }
    }
    /// Stored sorted, so equal sets encode alike and an unchanged choice never looks changed.
    private var hiddenSidebarCategoryList: [String] = []
    /// Settings > Security > "Require master password": days Touch ID may unlock before the
    /// master password is needed again (`AppVisibilityPolicy.reauthIntervalOptions`; 0 = every
    /// unlock, -1 = never). 14 days by default, as 1Password and Apple Passwords do. The name
    /// avoids "password", which settings sync forbids in field names.
    var reauthIntervalDays: Int = 14
    /// Lock when the last main window closes. Off by default: closing the window to the menu
    /// bar is how VaultPass is normally put away.
    var lockWhenWindowClosed: Bool = false
    /// System events that lock the vault. All on by default, as before they were settings.
    var lockOnSleep: Bool = true
    var lockOnScreenLock: Bool = true
    var lockOnScreensaver: Bool = true
    var lockOnUserSwitch: Bool = true

    init(serverURL: String = "", accountEmail: String = "", apiURL: String = "", identityURL: String = "", iconsURL: String = "", appearance: Appearance = .system) {
        self.serverURL = serverURL; self.accountEmail = accountEmail
        self.apiURL = apiURL; self.identityURL = identityURL; self.iconsURL = iconsURL; self.appearance = appearance
    }
    enum CodingKeys: String, CodingKey { case passkeyAliases, detailOrders, folderIcons, detailCardStyle, detailCardAccent, biometricUnlockPreferred, pwgenMode, pwgenLength, pwgenIncludeUppercase, pwgenIncludeLowercase, pwgenIncludeDigits, pwgenIncludeSymbols, pwgenAvoidAmbiguous, pwgenWordCount, pwgenSeparator, pwgenCapitalize, pwgenIncludeNumber, serverURL, accountEmail, apiURL, identityURL, iconsURL, appearance, schemaVersion, hideDockIcon, hideMenuBarIcon, launchAtLogin, revealTimeout, lockTimeout, syncInterval, revealSecretsByDefault, automaticUpdateChecks, quickAccessShortcutEnabled, quickAccessKeyCode, quickAccessModifiers, clearClipboardAutomatically, clipboardClearSeconds, vaultSortField, vaultSortDescending, vaultListFilter, itemHistoryEnabled, fieldIntegrations, loginOrder, interfaceSize, listDensity, theme, hiddenSidebarCategoryList = "hiddenSidebarCategories", reauthIntervalDays, lockWhenWindowClosed, lockOnSleep, lockOnScreenLock, lockOnScreensaver, lockOnUserSwitch }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        passkeyAliases = PasskeyAlias.bounded(((try? c.decode([String: DecodedPasskeyAlias].self, forKey: .passkeyAliases)) ?? [:]).compactMapValues(\.value))
        detailOrders = DetailLayout.bounded((try? c.decode([String: [String]].self, forKey: .detailOrders)) ?? [:])
        folderIcons = FolderIcons.bounded((try? c.decode([String: String].self, forKey: .folderIcons)) ?? [:])
        detailCardStyle = (try? c.decode(String.self, forKey: .detailCardStyle)) == "tinted" ? "tinted" : "system"
        let accent = (try? c.decode(String.self, forKey: .detailCardAccent)) ?? "blue"
        detailCardAccent = ["blue", "purple", "teal", "orange"].contains(accent) ? accent : "blue"
        biometricUnlockPreferred = try c.decodeIfPresent(Bool.self, forKey: .biometricUnlockPreferred) ?? biometricUnlockPreferred
        pwgenMode = try c.decodeIfPresent(String.self, forKey: .pwgenMode) ?? pwgenMode
        pwgenLength = try c.decodeIfPresent(Int.self, forKey: .pwgenLength) ?? pwgenLength
        pwgenIncludeUppercase = try c.decodeIfPresent(Bool.self, forKey: .pwgenIncludeUppercase) ?? pwgenIncludeUppercase
        pwgenIncludeLowercase = try c.decodeIfPresent(Bool.self, forKey: .pwgenIncludeLowercase) ?? pwgenIncludeLowercase
        pwgenIncludeDigits = try c.decodeIfPresent(Bool.self, forKey: .pwgenIncludeDigits) ?? pwgenIncludeDigits
        pwgenIncludeSymbols = try c.decodeIfPresent(Bool.self, forKey: .pwgenIncludeSymbols) ?? pwgenIncludeSymbols
        pwgenAvoidAmbiguous = try c.decodeIfPresent(Bool.self, forKey: .pwgenAvoidAmbiguous) ?? pwgenAvoidAmbiguous
        pwgenWordCount = try c.decodeIfPresent(Int.self, forKey: .pwgenWordCount) ?? pwgenWordCount
        pwgenSeparator = try c.decodeIfPresent(String.self, forKey: .pwgenSeparator) ?? pwgenSeparator
        pwgenCapitalize = try c.decodeIfPresent(Bool.self, forKey: .pwgenCapitalize) ?? pwgenCapitalize
        pwgenIncludeNumber = try c.decodeIfPresent(Bool.self, forKey: .pwgenIncludeNumber) ?? pwgenIncludeNumber

        serverURL = try c.decodeIfPresent(String.self, forKey: .serverURL) ?? serverURL
        accountEmail = try c.decodeIfPresent(String.self, forKey: .accountEmail) ?? accountEmail
        apiURL = try c.decodeIfPresent(String.self, forKey: .apiURL) ?? apiURL
        identityURL = try c.decodeIfPresent(String.self, forKey: .identityURL) ?? identityURL
        iconsURL = try c.decodeIfPresent(String.self, forKey: .iconsURL) ?? iconsURL
        appearance = Appearance(rawValue: try c.decodeIfPresent(String.self, forKey: .appearance) ?? "system") ?? .system
        schemaVersion = try c.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? schemaVersion
        hideDockIcon = try c.decodeIfPresent(Bool.self, forKey: .hideDockIcon) ?? hideDockIcon
        hideMenuBarIcon = try c.decodeIfPresent(Bool.self, forKey: .hideMenuBarIcon) ?? hideMenuBarIcon
        launchAtLogin = try c.decodeIfPresent(Bool.self, forKey: .launchAtLogin) ?? launchAtLogin
        revealTimeout = try c.decodeIfPresent(Double.self, forKey: .revealTimeout) ?? revealTimeout
        lockTimeout = try c.decodeIfPresent(Double.self, forKey: .lockTimeout) ?? lockTimeout
        syncInterval = try c.decodeIfPresent(Double.self, forKey: .syncInterval) ?? syncInterval
        // Fields added after schema 2 shipped: absent in older payloads, so tolerated.
        revealSecretsByDefault = try c.decodeIfPresent(Bool.self, forKey: .revealSecretsByDefault) ?? revealSecretsByDefault
        automaticUpdateChecks = try c.decodeIfPresent(Bool.self, forKey: .automaticUpdateChecks) ?? automaticUpdateChecks
        quickAccessShortcutEnabled = try c.decodeIfPresent(Bool.self, forKey: .quickAccessShortcutEnabled) ?? quickAccessShortcutEnabled
        quickAccessKeyCode = try c.decodeIfPresent(Int.self, forKey: .quickAccessKeyCode) ?? quickAccessKeyCode
        quickAccessModifiers = try c.decodeIfPresent(Int.self, forKey: .quickAccessModifiers) ?? quickAccessModifiers
        clearClipboardAutomatically = try c.decodeIfPresent(Bool.self, forKey: .clearClipboardAutomatically) ?? clearClipboardAutomatically
        clipboardClearSeconds = try c.decodeIfPresent(Double.self, forKey: .clipboardClearSeconds) ?? clipboardClearSeconds
        // An option a newer Mac added falls back to the default instead of rejecting the payload.
        if let value = try c.decodeIfPresent(String.self, forKey: .vaultSortField), Self.sortFieldOptions.contains(value) {
            vaultSortField = value
        }
        vaultSortDescending = try c.decodeIfPresent(Bool.self, forKey: .vaultSortDescending) ?? vaultSortDescending
        if let value = try c.decodeIfPresent(String.self, forKey: .vaultListFilter), Self.listFilterOptions.contains(value) {
            vaultListFilter = value
        }
        itemHistoryEnabled = try c.decodeIfPresent(Bool.self, forKey: .itemHistoryEnabled) ?? itemHistoryEnabled
        fieldIntegrations = try c.decodeIfPresent(FieldIntegrationSettings.self, forKey: .fieldIntegrations) ?? fieldIntegrations
        loginOrder = LoginOrder(storedValue: try c.decodeIfPresent(String.self, forKey: .loginOrder))
        // Unknown values (a newer Mac, a damaged record) fall back to the default look.
        if let value = try c.decodeIfPresent(String.self, forKey: .interfaceSize), Self.interfaceSizeOptions.contains(value) {
            interfaceSize = value
        }
        if let value = try c.decodeIfPresent(String.self, forKey: .listDensity), Self.listDensityOptions.contains(value) {
            listDensity = value
        }
        if let value = try c.decodeIfPresent(String.self, forKey: .theme), Self.themeOptions.contains(value) {
            theme = value
        }
        // Added later: absent in older payloads. Keys a newer Mac knows are kept (they are never
        // free text), malformed ones are dropped instead of rejecting the whole payload.
        if let values = try? c.decodeIfPresent([String].self, forKey: .hiddenSidebarCategoryList) {
            hiddenSidebarCategories = Set(values.filter(HiddenSidebarCategories.isKey).prefix(HiddenSidebarCategories.maxCount))
        }
        // Security choices added later: absent in older payloads, so the defaults apply. An
        // interval a newer Mac added falls back to the default rather than rejecting the payload.
        if let value = try c.decodeIfPresent(Int.self, forKey: .reauthIntervalDays),
           AppVisibilityPolicy.reauthIntervalOptions.contains(value) {
            reauthIntervalDays = value
        }
        lockWhenWindowClosed = try c.decodeIfPresent(Bool.self, forKey: .lockWhenWindowClosed) ?? lockWhenWindowClosed
        lockOnSleep = try c.decodeIfPresent(Bool.self, forKey: .lockOnSleep) ?? lockOnSleep
        lockOnScreenLock = try c.decodeIfPresent(Bool.self, forKey: .lockOnScreenLock) ?? lockOnScreenLock
        lockOnScreensaver = try c.decodeIfPresent(Bool.self, forKey: .lockOnScreensaver) ?? lockOnScreensaver
        lockOnUserSwitch = try c.decodeIfPresent(Bool.self, forKey: .lockOnUserSwitch) ?? lockOnUserSwitch
    }

    /// The system events that lock the vault, as chosen in Settings > Security.
    var lockTriggers: LockTriggers {
        LockTriggers(sleep: lockOnSleep, screenLock: lockOnScreenLock, screensaver: lockOnScreensaver,
                     userSwitch: lockOnUserSwitch, windowClosed: lockWhenWindowClosed)
    }

    /// Sort and filter names are short ASCII identifiers, never free text.
    static func isOptionName(_ value: String) -> Bool {
        (1...32).contains(value.count) && value.unicodeScalars.allSatisfy { $0.isASCII && CharacterSet.alphanumerics.contains($0) }
    }

    /// The only values the synced sort and filter fields may hold (`ItemListSort` and
    /// `ItemListFilter` raw values). A closed list, so these fields can never carry an item
    /// name or search text to iCloud; a test keeps it in step with the Presentation enums.
    static let sortFieldOptions: Set<String> = ["name", "modified", "created"]
    static let listFilterOptions: Set<String> = ["all", "oneTimeCode", "passkey", "attachments", "shared", "reprompt"]
    /// Closed lists for Settings > Appearance, kept in step with `InterfaceSize`, `ListDensity`
    /// and `AppTheme` by a test.
    static let interfaceSizeOptions: Set<String> = ["small", "default", "large", "extraLarge"]
    static let listDensityOptions: Set<String> = ["compact", "default", "comfortable"]
    static let themeOptions: Set<String> = ["system", "graphite", "blue", "indigo", "green", "orange", "rose"]

    var quickAccessShortcut: HotKeyShortcut {
        get { HotKeyShortcut(keyCode: quickAccessKeyCode, modifiers: quickAccessModifiers) }
        set { quickAccessKeyCode = newValue.keyCode; quickAccessModifiers = newValue.modifiers }
    }

    func validate() throws {
        guard revealTimeout.isFinite, lockTimeout.isFinite, syncInterval.isFinite,
              revealTimeout >= 0, lockTimeout >= 0, syncInterval >= 0,
              (5...128).contains(pwgenLength), (3...20).contains(pwgenWordCount),
              quickAccessShortcut.isValid,
              clipboardClearSeconds.isFinite, clipboardClearSeconds > 0,
              Self.sortFieldOptions.contains(vaultSortField), Self.listFilterOptions.contains(vaultListFilter),
              Self.interfaceSizeOptions.contains(interfaceSize), Self.listDensityOptions.contains(listDensity),
              Self.themeOptions.contains(theme),
              AppVisibilityPolicy.reauthIntervalOptions.contains(reauthIntervalDays),
              hiddenSidebarCategoryList.count <= HiddenSidebarCategories.maxCount,
              hiddenSidebarCategoryList.allSatisfy(HiddenSidebarCategories.isKey),
              ["password", "passphrase"].contains(pwgenMode) else { throw SettingsSyncError.invalidRemoteSettings }
        guard passkeyAliases == PasskeyAlias.bounded(passkeyAliases),
              detailOrders == DetailLayout.bounded(detailOrders), folderIcons == FolderIcons.bounded(folderIcons),
              ["system", "tinted"].contains(detailCardStyle),
              ["blue", "purple", "teal", "orange"].contains(detailCardAccent) else { throw SettingsSyncError.invalidRemoteSettings }
        try fieldIntegrations.validate()
        for value in [serverURL, apiURL, identityURL, iconsURL] where !value.isEmpty {
            guard let url = URL(string: value), url.scheme?.lowercased() == "https",
                  let host = url.host, !host.isEmpty, url.user == nil, url.password == nil,
                  url.query == nil, url.fragment == nil else {
                throw SettingsSyncError.invalidServer
            }
        }
    }
}

/// Keys of the sidebar categories that Settings can hide. Short ASCII identifiers derived from
/// the selection, never a folder, collection or tag name, so the synced setting cannot carry
/// vault content to iCloud.
nonisolated enum HiddenSidebarCategories {
    static let favorites = "favorites"
    static let passkeys = "passkeys"
    static let verificationCodes = "verificationCodes"
    static let securityCheck = "securityCheck"
    /// The whole Tags section.
    static let tags = "tags"
    static let maxCount = 64

    /// The key that hides `selection`, or nil when it cannot be hidden (All Items, Trash,
    /// folders, collections). Every tag is hidden with the Tags section.
    static func key(for selection: SidebarSelection) -> String? {
        switch selection {
        case .favorites: favorites
        case .passkeys: passkeys
        case .verificationCodes: verificationCodes
        case .securityCheck: securityCheck
        case .type(let type): "type.\(type.rawValue)"
        case .template(let template): "template.\(template.rawValue)"
        case .tag: tags
        case .allItems, .trash, .archive, .folder, .newFolder, .organization, .collection, .newCollection: nil
        }
    }

    /// Every key this version can hide, in sidebar order.
    static var all: [String] {
        [favorites, passkeys, verificationCodes, securityCheck]
            + ItemType.allCases.map { "type.\($0.rawValue)" }
            + ItemTemplate.allCases.map { "template.\($0.rawValue)" }
            + [tags]
    }

    static func isHidden(_ selection: SidebarSelection, in hidden: Set<String>) -> Bool {
        key(for: selection).map(hidden.contains) ?? false
    }

    /// A well-formed key ("type.login", "template.bank-account"), also one from a newer version.
    static func isKey(_ value: String) -> Bool {
        (1...64).contains(value.count) && value.unicodeScalars.allSatisfy {
            $0.isASCII && (CharacterSet.alphanumerics.contains($0) || $0 == "." || $0 == "-")
        }
    }
}

nonisolated enum SettingsSyncError: LocalizedError {
    case invalidServer, unavailable, invalidRemoteSettings, passwordLengthClamped
    var errorDescription: String? {
        switch self {
        case .passwordLengthClamped: "Password length was clamped to the supported range (5–128)."
        case .invalidServer: "Server addresses must be HTTPS URLs without credentials, queries or fragments."
        case .unavailable: "iCloud settings could not synchronize. Check your iCloud account."
        case .invalidRemoteSettings: "The iCloud settings could not be read."
        }
    }
}

@MainActor
protocol SettingsSyncRepository: AnyObject {
    var isEnabled: Bool { get }
    var settings: NonSecretSettings { get }
    var error: SettingsSyncError? { get }
    var onChange: (@MainActor () -> Void)? { get set }
    var onRemoteChange: (@MainActor () -> Void)? { get set }
    func setEnabled(_ enabled: Bool)
    func update(_ settings: NonSecretSettings) throws
}

typealias NonSecretSettings = AppSettings

nonisolated enum AppVisibilityPolicy {
    static func stricterTimeout(local: Double, remote: Double) -> Double {
        remote == 0 ? local : (local == 0 ? remote : min(local, remote))
    }
    /// "Lock after inactivity": seconds without input before the vault locks. 0 = Never.
    /// Sleep, screen lock, screen saver and user switching lock as chosen in Settings.
    static let lockTimeoutOptions: [Double] = [60, 300, 600, 1800, 3600, 86_400, 0]

    /// Picker rows: the fixed options plus a stored value outside them (an older or synced
    /// choice such as 15 minutes), so the picker never shows an empty selection.
    static func lockTimeoutRows(current: Double) -> [Double] {
        lockTimeoutOptions.contains(current) ? lockTimeoutOptions
            : (lockTimeoutOptions.filter { $0 > 0 } + [current]).sorted() + [0]
    }

    /// Seconds until the unlocked vault has to be looked at again: when it may lock or sync,
    /// at least 1 (no busy loop) and at most 15 (input activity moves the lock moment).
    /// Nil when nothing can be due (auto-lock off, no sync scheduled): then nothing wakes the
    /// app, and a settings, connectivity, sync or wake change schedules the next check.
    static func nextCheck(untilLock: TimeInterval, untilSync: TimeInterval) -> TimeInterval? {
        let due = min(untilLock, untilSync)
        guard due.isFinite else { return nil }
        return min(max(due, 1), 15)
    }

    /// `idle` is the user's input idle time; `unlockedFor` is wall-clock time since unlock
    /// (`Date` arithmetic, so time asleep counts). Both must reach the timeout.
    static func shouldLock(timeout: Double, idle: Double, unlockedFor: Double) -> Bool {
        timeout > 0 && idle >= timeout && unlockedFor >= timeout
    }
    /// A remote Mac may hide secrets here, but cannot make this Mac show them.
    static func stricterReveal(local: Bool, remote: Bool) -> Bool { local && remote }
    /// Another Mac may turn clipboard clearing on here, never off.
    static func stricterClipboardClearing(local: Bool, remote: Bool) -> Bool { local || remote }
    /// Item history keeps earlier passwords on this Mac. Another Mac may stop that
    /// recording here, but cannot start it.
    static func stricterItemHistory(local: Bool, remote: Bool) -> Bool { local && remote }

    static let clipboardClearOptions: [Double] = [30, 60, 120, 300]

    /// The fixed options plus a stored value outside them, in order.
    static func clipboardClearRows(current: Double) -> [Double] {
        clipboardClearOptions.contains(current) || current <= 0 ? clipboardClearOptions
            : (clipboardClearOptions + [current]).sorted()
    }
    static func requiresConfirmation(hideDock: Bool, hideMenuBar: Bool) -> Bool { hideDock && hideMenuBar }

    /// The Dock icon stays while a window is open (⌘Tab and the Dock must reach it). With
    /// no window open it follows the setting, but hiding both icons needs explicit consent.
    static func showsDockIcon(hideDockIcon: Bool, hideMenuBarIcon: Bool, hideAllConsent: Bool,
                              hasOpenWindow: Bool) -> Bool {
        if hasOpenWindow { return true }
        return !(hideDockIcon && (!hideMenuBarIcon || hideAllConsent))
    }

    enum LoginItemAction: Equatable { case register, unregister, none }

    /// What to do with the login item. Registering needs this Mac's own consent, because
    /// the preference itself syncs from other Macs.
    static func loginItemAction(wanted: Bool, consented: Bool, registered: Bool) -> LoginItemAction {
        if wanted { return consented && !registered ? .register : .none }
        return registered ? .unregister : .none
    }

    /// macOS removed or restored the menu bar icon (⌘-drag out of the menu bar). Returns
    /// the settings to store, or nil when nothing changes. Hiding the menu bar icon while
    /// the Dock icon is hidden is allowed: without hide-all consent the Dock icon returns
    /// (`showsDockIcon`), so VaultPass stays reachable.
    static func menuBarIconInsertionChanged(_ inserted: Bool, settings: AppSettings) -> AppSettings? {
        guard settings.hideMenuBarIcon == inserted else { return nil }
        var next = settings
        next.hideMenuBarIcon = !inserted
        return next
    }

    /// "Require master password" choices in days: every unlock, 1, 7, 14, 30 days, never (-1).
    static let reauthIntervalOptions: [Int] = [0, 1, 7, 14, 30, -1]
    static let reauthNever = -1

    /// Another Mac may shorten how long Touch ID unlocks without the master password here,
    /// never lengthen it (Never counts as longest).
    static func stricterReauthInterval(local: Int, remote: Int) -> Int {
        func length(_ days: Int) -> Int { days == reauthNever ? Int.max : days }
        return length(remote) < length(local) ? remote : local
    }

    /// Another Mac may turn a lock trigger on here, never off.
    static func stricterLockTrigger(local: Bool, remote: Bool) -> Bool { local || remote }

    /// Whether Touch ID must wait for the master password.
    ///
    /// - Security goal: biometrics alone do not keep a vault open forever; the master password
    ///   is proven again at least every `intervalDays` (Settings > Security).
    /// - Fails closed: no record (first unlock after this setting shipped, or after a restore)
    ///   and a record in the future (the clock was set back) both require the password.
    /// - Relaunch: unchanged. Quitting and reopening VaultPass does not by itself require the
    ///   password; only the interval (or "Every unlock") does.
    static func requiresMasterPassword(lastPasswordUnlock: Date?, intervalDays: Int, now: Date) -> Bool {
        if intervalDays == reauthNever { return false }
        guard intervalDays > 0, let last = lastPasswordUnlock, last <= now else { return true }
        return now.timeIntervalSince(last) >= Double(intervalDays) * 86_400
    }

    /// Lock when a main window closes only if the setting is on and no other main window
    /// (visible or minimized) stays open; Settings and About windows do not count.
    static func shouldLockOnWindowClose(enabled: Bool, closingIsMain: Bool, otherMainWindows: Int) -> Bool {
        enabled && closingIsMain && otherMainWindows == 0
    }

    /// ⌘Q and Quit Completely ask first only when closing would discard work.
    static func needsDiscardConfirmation(hasSheet: Bool, hasUnsavedEdit: Bool) -> Bool {
        hasSheet || hasUnsavedEdit
    }
}

// MARK: - Lock triggers

/// A system event that can lock the vault.
nonisolated enum SystemLockEvent: Equatable, Sendable {
    case sleep, screenLock, screensaver, userSwitch
}

/// Which system events lock the vault (Settings > Security). The defaults are the behaviour
/// from before these were settings: every system event locks, closing the window does not.
nonisolated struct LockTriggers: Equatable, Sendable {
    var sleep = true
    var screenLock = true
    var screensaver = true
    var userSwitch = true
    var windowClosed = false

    func shouldLock(on event: SystemLockEvent) -> Bool {
        switch event {
        case .sleep: sleep
        case .screenLock: screenLock
        case .screensaver: screensaver
        case .userSwitch: userSwitch
        }
    }
}

/// History travels separately from non-secret settings. Values are available only while unlocked.
nonisolated enum HistoryList: String, CaseIterable, Codable { case search, viewed, used }

nonisolated struct HistorySnapshot: Equatable {
    var search: [String] = []
    var viewed: [String] = []
    var used: [String] = []
}

@MainActor
protocol ActivityHistoryRepository: AnyObject {
    var enabled: Bool { get }
    var onReady: ((Bool) -> Void)? { get set }
    var onSnapshot: ((HistorySnapshot) -> Void)? { get set }
    var onError: ((String?) -> Void)? { get set }
    func setEnabled(_ value: Bool)
    func open(_ account: Account)
    func close()
    func record(_ value: String, in list: HistoryList)
    func remove(_ value: String, from list: HistoryList)
    func clear(_ lists: [HistoryList])
}
