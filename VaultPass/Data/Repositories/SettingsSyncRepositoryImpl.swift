import Foundation
import LocalAuthentication
import os.log

@MainActor
protocol SettingsKeyValueStore: AnyObject {
    var onExternalChange: (@MainActor () -> Void)? { get set }
    func data(forKey key: String) -> Data?
    func set(_ data: Data, forKey key: String)
    func synchronize() -> Bool
    func keys(withPrefix prefix: String) -> [String]
}

@MainActor
final class UbiquitousSettingsStore: SettingsKeyValueStore {
    var onExternalChange: (@MainActor () -> Void)?
    private let store: NSUbiquitousKeyValueStore
    private nonisolated(unsafe) var observer: NSObjectProtocol?

    init(store: NSUbiquitousKeyValueStore = .default) {
        self.store = store
        observer = NotificationCenter.default.addObserver(
            forName: NSUbiquitousKeyValueStore.didChangeExternallyNotification,
            object: store, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in self?.onExternalChange?() }
        }
    }

    func data(forKey key: String) -> Data? { store.data(forKey: key) }
    func set(_ data: Data, forKey key: String) { store.set(data, forKey: key) }
    func synchronize() -> Bool { store.synchronize() }
    func keys(withPrefix prefix: String) -> [String] {
        store.dictionaryRepresentation.keys.filter { $0.hasPrefix(prefix) }
    }
    deinit { if let observer { NotificationCenter.default.removeObserver(observer) } }
}

nonisolated struct SettingsSyncEnvelope: Codable {
    let settings: NonSecretSettings
    let modifiedAt: Date
    let writer: String
    var keyDates: [String: Date]? = nil
    var keyWriters: [String: String]? = nil

    func isNewer(than other: Self) -> Bool {
        modifiedAt > other.modifiedAt || (modifiedAt == other.modifiedAt && writer > other.writer)
    }
}

/// Only the typed non-secret payload crosses the iCloud boundary. Authentication,
/// biometric permissions and vault data are deliberately inaccessible to this repository.
@MainActor
final class SettingsSyncRepositoryImpl: SettingsSyncRepository {
    static let cloudKey = "vaultpass.nonSecretSettings.v1"
    /// Mirror read by the vault views (`@AppStorage(..., store: AppDefaults.store)`).
    static let secretsVisibleKey = "secretsVisibleByDefault"
    /// Mirrors of the vault list's @AppStorage keys (ItemListSort / ItemListFilter).
    static let sortFieldKey = "vaultSortField"
    static let sortDescendingKey = "vaultSortDescending"
    static let listFilterKey = "vaultListFilter"
    private static let localKey = "vaultpass.localNonSecretSettings.v1"
    // This device's approved login destination never travels in the cloud envelope.
    private static let approvedKey = "vaultpass.localApprovedServer.v1"
    private static let enabledKey = "vaultpass.settingsSyncEnabled"
    private let store: any SettingsKeyValueStore
    private let defaults: UserDefaults
    private let writer = UUID().uuidString
    private let logger = Logger(subsystem: "com.vaultpass", category: "SettingsSync")
    private nonisolated(unsafe) var defaultsObserver: NSObjectProtocol?
    private var applyingDefaults = false
    private var lastBiometricEnabled: Bool
    private var envelope: SettingsSyncEnvelope
    private(set) var isEnabled: Bool
    private(set) var error: SettingsSyncError?
    var onRemoteChange: (@MainActor () -> Void)?
    var onChange: (@MainActor () -> Void)?
    var settings: NonSecretSettings { envelope.settings }
    private(set) var securityNotice: String?
    private var unknownValues: [String: NSObject] = [:]
    private var futureSchema = false
    private(set) var approvedServer = AppSettings()

    func rememberApprovedServer(_ source: AppSettings) {
        let values = [source.serverURL, source.apiURL, source.identityURL, source.iconsURL, source.accountEmail]
        guard defaults.stringArray(forKey: Self.approvedKey) != values else { return }
        approvedServer.serverURL = source.serverURL
        approvedServer.apiURL = source.apiURL
        approvedServer.identityURL = source.identityURL
        approvedServer.iconsURL = source.iconsURL
        approvedServer.accountEmail = source.accountEmail
        defaults.set(values, forKey: Self.approvedKey)
    }

    private var lastRemoteSettings: Data?
    private var publishTask: Task<Void, Never>?
    var biometricSupported: () -> Bool = { LAContext().canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil) }


    init(store: any SettingsKeyValueStore, defaults: UserDefaults = AppDefaults.store) {
        self.store = store
        self.defaults = defaults
        self.lastBiometricEnabled = defaults.bool(forKey: "biometricUnlockEnabled")
        self.isEnabled = defaults.bool(forKey: Self.enabledKey)
        self.envelope = SettingsSyncEnvelope(settings: NonSecretSettings(), modifiedAt: .distantPast, writer: "")
        if let data = defaults.data(forKey: Self.localKey) {
            do {
                let saved = try JSONDecoder().decode(SettingsSyncEnvelope.self, from: data)
                try saved.settings.validate()
                envelope = saved
                let raw = try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
                let known = try JSONSerialization.jsonObject(with: JSONEncoder().encode(saved.settings)) as? [String: Any] ?? [:]
                for (key, value) in raw["settings"] as? [String: NSObject] ?? [:] where known[key] == nil { unknownValues[key] = value }
            } catch { fail(.invalidRemoteSettings) }
        }
        // Restore before synchronize() can deliver a remote proposal, including on cold launch.
        if let values = defaults.stringArray(forKey: Self.approvedKey), values.count == 5 {
            approvedServer.serverURL = values[0]
            approvedServer.apiURL = values[1]
            approvedServer.identityURL = values[2]
            approvedServer.iconsURL = values[3]
            approvedServer.accountEmail = values[4]
            if (try? approvedServer.validate()) == nil { approvedServer = AppSettings() }
        } else {
            rememberApprovedServer(envelope.settings)
        }
        store.onExternalChange = { [weak self] in self?.receiveExternalChange() }
        capturePreferences()
        defaults.set(settings.revealTimeout, forKey: "secretRevealTimeoutSeconds")
        defaults.set(settings.revealSecretsByDefault, forKey: Self.secretsVisibleKey)
        defaultsObserver = NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: defaults, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in self?.capturePreferences() }
        }
        if isEnabled { synchronize() }
    }
    deinit { if let defaultsObserver { NotificationCenter.default.removeObserver(defaultsObserver) } }

    private func capturePreferences() {
        guard !applyingDefaults else { return }
        var next = settings
        let biometricEnabled = defaults.bool(forKey: "biometricUnlockEnabled")
        if biometricEnabled != lastBiometricEnabled {
            next.biometricUnlockPreferred = biometricEnabled
            lastBiometricEnabled = biometricEnabled
        }
        if defaults.object(forKey: "pwgen.mode") != nil { next.pwgenMode = defaults.string(forKey: "pwgen.mode") ?? next.pwgenMode }
        if defaults.object(forKey: "pwgen.length") != nil { next.pwgenLength = min(128, max(5, defaults.integer(forKey: "pwgen.length"))) }
        if defaults.object(forKey: "pwgen.includeUppercase") != nil { next.pwgenIncludeUppercase = defaults.bool(forKey: "pwgen.includeUppercase") }
        if defaults.object(forKey: "pwgen.includeLowercase") != nil { next.pwgenIncludeLowercase = defaults.bool(forKey: "pwgen.includeLowercase") }
        if defaults.object(forKey: "pwgen.includeDigits") != nil { next.pwgenIncludeDigits = defaults.bool(forKey: "pwgen.includeDigits") }
        if defaults.object(forKey: "pwgen.includeSymbols") != nil { next.pwgenIncludeSymbols = defaults.bool(forKey: "pwgen.includeSymbols") }
        if defaults.object(forKey: "pwgen.avoidAmbiguous") != nil { next.pwgenAvoidAmbiguous = defaults.bool(forKey: "pwgen.avoidAmbiguous") }
        if defaults.object(forKey: "pwgen.wordCount") != nil { next.pwgenWordCount = defaults.integer(forKey: "pwgen.wordCount") }
        if defaults.object(forKey: "pwgen.separator") != nil { next.pwgenSeparator = defaults.string(forKey: "pwgen.separator") ?? next.pwgenSeparator }
        if defaults.object(forKey: "pwgen.capitalize") != nil { next.pwgenCapitalize = defaults.bool(forKey: "pwgen.capitalize") }
        if defaults.object(forKey: "pwgen.includeNumber") != nil { next.pwgenIncludeNumber = defaults.bool(forKey: "pwgen.includeNumber") }
        // Preferences that views write through @AppStorage(..., store: AppDefaults.store).
        if let value = defaults.string(forKey: Self.sortFieldKey), AppSettings.sortFieldOptions.contains(value) { next.vaultSortField = value }
        if defaults.object(forKey: Self.sortDescendingKey) != nil { next.vaultSortDescending = defaults.bool(forKey: Self.sortDescendingKey) }
        if let value = defaults.string(forKey: Self.listFilterKey), AppSettings.listFilterOptions.contains(value) { next.vaultListFilter = value }
        if defaults.object(forKey: AppDefaults.itemHistoryEnabledKey) != nil {
            next.itemHistoryEnabled = defaults.bool(forKey: AppDefaults.itemHistoryEnabledKey)
        }
        do {
            let clamped = defaults.object(forKey: "pwgen.length") != nil && defaults.integer(forKey: "pwgen.length") != next.pwgenLength
            try update(next)
            if clamped {
                // update() skips persistence if the validated value already matches the model.
                if defaults.integer(forKey: "pwgen.length") != next.pwgenLength {
                    defaults.set(next.pwgenLength, forKey: "pwgen.length")
                }
                fail(.passwordLengthClamped)
            }
        } catch { fail(.invalidRemoteSettings) }
    }

    func setEnabled(_ enabled: Bool) {
        isEnabled = enabled
        lastRemoteSettings = nil
        defaults.set(enabled, forKey: Self.enabledKey)
        error = nil
        if enabled { synchronize() }
        onChange?()
    }

    func update(_ settings: NonSecretSettings) throws {
        try settings.validate()
        guard settings != envelope.settings else { return }
        // Advance beyond the last observed timestamp, including a clock-skewed remote write.
        let date = max(Date(), envelope.modifiedAt.addingTimeInterval(0.001))
        let old = try JSONSerialization.jsonObject(with: JSONEncoder().encode(envelope.settings)) as? [String: NSObject] ?? [:]
        let new = try JSONSerialization.jsonObject(with: JSONEncoder().encode(settings)) as? [String: NSObject] ?? [:]
        var dates = envelope.keyDates ?? Dictionary(uniqueKeysWithValues: old.keys.map { ($0, envelope.modifiedAt) })
        var writers = envelope.keyWriters ?? Dictionary(uniqueKeysWithValues: old.keys.map { ($0, envelope.writer) })
        for key in new.keys where old[key] != new[key] { dates[key] = date; writers[key] = writer }
        envelope = SettingsSyncEnvelope(settings: settings, modifiedAt: date, writer: writer, keyDates: dates, keyWriters: writers)
        try persistLocal()
        if isEnabled { schedulePublish() }
        onChange?()
    }

    private func synchronize() {
        let available = store.synchronize()
        receiveExternalChange()
        // Successfully decoding a cached payload does not confirm connectivity.
        if !available && error == nil { fail(.unavailable) }
        if store.data(forKey: Self.cloudKey) == nil { schedulePublish() }
    }

    private func receiveExternalChange() {
        guard isEnabled, let data = store.data(forKey: Self.cloudKey) else {
            lastRemoteSettings = nil
            return
        }
        guard data != lastRemoteSettings else { return }
        lastRemoteSettings = nil
        do {
            let remote = try JSONDecoder().decode(SettingsSyncEnvelope.self, from: data)
            futureSchema = remote.settings.schemaVersion > AppSettings().schemaVersion
            guard !futureSchema else { publishTask?.cancel(); return }
            try remote.settings.validate()
            var localValues = try JSONSerialization.jsonObject(with: JSONEncoder().encode(envelope.settings)) as? [String: NSObject] ?? [:]
            let raw = try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
            let remoteValues = raw["settings"] as? [String: NSObject] ?? [:]
            let aliases = PasskeyAlias.merge(envelope.settings.passkeyAliases, remote.settings.passkeyAliases)
            localValues["passkeyAliases"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(aliases)) as? NSObject
            let knownKeys = Set(localValues.keys)
            securityNotice = nil
            var dates = envelope.keyDates ?? Dictionary(uniqueKeysWithValues: localValues.keys.map { ($0, envelope.modifiedAt) })
            var writers = envelope.keyWriters ?? Dictionary(uniqueKeysWithValues: localValues.keys.map { ($0, envelope.writer) })
            for (key, value) in remoteValues {
                if key == "passkeyAliases" { continue }
                let date = remote.keyDates?[key] ?? remote.modifiedAt
                let author = remote.keyWriters?[key] ?? remote.writer
                let localDate = dates[key] ?? .distantPast
                if date > localDate || (date == localDate && author > (writers[key] ?? "")) {
                    var accepted = value
                    if key == "lockTimeout" || key == "revealTimeout" || key == "clipboardClearSeconds", let number = value as? NSNumber, let local = localValues[key] as? NSNumber {
                        accepted = NSNumber(value: AppVisibilityPolicy.stricterTimeout(local: local.doubleValue, remote: number.doubleValue))
                    }
                    if key == "revealSecretsByDefault", let local = localValues[key] as? NSNumber {
                        // Showing secrets weakens protection: another Mac may hide them here, never show them.
                        accepted = NSNumber(value: AppVisibilityPolicy.stricterReveal(local: local.boolValue, remote: (value as? NSNumber)?.boolValue == true))
                    }
                    if key == "clearClipboardAutomatically", let local = localValues[key] as? NSNumber {
                        accepted = NSNumber(value: AppVisibilityPolicy.stricterClipboardClearing(local: local.boolValue, remote: (value as? NSNumber)?.boolValue == true))
                    }
                    if key == "itemHistoryEnabled", let local = localValues[key] as? NSNumber {
                        accepted = NSNumber(value: AppVisibilityPolicy.stricterItemHistory(local: local.boolValue, remote: (value as? NSNumber)?.boolValue == true))
                    }
                    if key == "reauthIntervalDays", let local = localValues[key] as? NSNumber, let number = value as? NSNumber {
                        // Another Mac may ask for the master password sooner here, never later.
                        accepted = NSNumber(value: AppVisibilityPolicy.stricterReauthInterval(local: local.intValue, remote: number.intValue))
                    }
                    if ["lockOnSleep", "lockOnScreenLock", "lockOnScreensaver", "lockOnUserSwitch", "lockWhenWindowClosed"].contains(key),
                       let local = localValues[key] as? NSNumber {
                        accepted = NSNumber(value: AppVisibilityPolicy.stricterLockTrigger(local: local.boolValue, remote: (value as? NSNumber)?.boolValue == true))
                    }
                    if key == "biometricUnlockPreferred" {
                        // Remote preferences cannot disable an existing local protection.
                        accepted = NSNumber(value: settings.biometricUnlockPreferred || ((value as? NSNumber)?.boolValue == true && biometricSupported()))
                    }
                    if accepted != value { securityNotice = "Security settings from another device were limited to preserve this device’s protection." }
                    if !knownKeys.contains(key) { unknownValues[key] = accepted }
                    localValues[key] = accepted; dates[key] = date; writers[key] = author
                }
            }
            let merged = try JSONDecoder().decode(AppSettings.self, from: JSONSerialization.data(withJSONObject: localValues))
            try merged.validate()
            envelope = SettingsSyncEnvelope(settings: merged, modifiedAt: max(remote.modifiedAt, envelope.modifiedAt), writer: max(remote.writer, envelope.writer), keyDates: dates, keyWriters: writers)
            try persistLocal()
            lastRemoteSettings = data
            error = nil
            onRemoteChange?()
            let hasNewerKey = dates.contains { key, date in
                let remoteDate = remote.keyDates?[key] ?? remote.modifiedAt
                return date > remoteDate || (date == remoteDate && (writers[key] ?? "") > (remote.keyWriters?[key] ?? remote.writer))
            }
            if hasNewerKey || aliases != remote.settings.passkeyAliases { schedulePublish() }
        } catch { fail(.invalidRemoteSettings) }
    }

    private func persistLocal() throws {
        applyingDefaults = true
        defer { applyingDefaults = false }
        var raw = try JSONSerialization.jsonObject(with: JSONEncoder().encode(envelope)) as! [String: Any]
        var values = raw["settings"] as! [String: Any]
        for (key, value) in unknownValues where values[key] == nil { values[key] = value }
        raw["settings"] = values
        defaults.set(try JSONSerialization.data(withJSONObject: raw), forKey: Self.localKey)
        defaults.set(settings.revealTimeout, forKey: "secretRevealTimeoutSeconds")
        defaults.set(settings.revealSecretsByDefault, forKey: Self.secretsVisibleKey)
        defaults.set(settings.pwgenMode, forKey: "pwgen.mode")
        defaults.set(settings.pwgenLength, forKey: "pwgen.length")
        defaults.set(settings.pwgenIncludeUppercase, forKey: "pwgen.includeUppercase")
        defaults.set(settings.pwgenIncludeLowercase, forKey: "pwgen.includeLowercase")
        defaults.set(settings.pwgenIncludeDigits, forKey: "pwgen.includeDigits")
        defaults.set(settings.pwgenIncludeSymbols, forKey: "pwgen.includeSymbols")
        defaults.set(settings.pwgenAvoidAmbiguous, forKey: "pwgen.avoidAmbiguous")
        defaults.set(settings.pwgenWordCount, forKey: "pwgen.wordCount")
        defaults.set(settings.pwgenSeparator, forKey: "pwgen.separator")
        defaults.set(settings.pwgenCapitalize, forKey: "pwgen.capitalize")
        defaults.set(settings.pwgenIncludeNumber, forKey: "pwgen.includeNumber")
        defaults.set(settings.vaultSortField, forKey: Self.sortFieldKey)
        defaults.set(settings.vaultSortDescending, forKey: Self.sortDescendingKey)
        defaults.set(settings.vaultListFilter, forKey: Self.listFilterKey)
        defaults.set(settings.itemHistoryEnabled, forKey: AppDefaults.itemHistoryEnabledKey)

    }

    private func schedulePublish() {
        publishTask?.cancel()
        publishTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
            self?.publish()
        }
    }
    func publish() {
        guard isEnabled else { return }
        receiveExternalChange()
        guard !futureSchema else { return }
        do {
            if let data = store.data(forKey: Self.cloudKey) {
                let remote = try JSONDecoder().decode(SettingsSyncEnvelope.self, from: data)
                let keys = try JSONSerialization.jsonObject(with: JSONEncoder().encode(envelope.settings)) as? [String: Any] ?? [:]
                // Aliases merge per entry, outside the per-key timestamps: a name only this device
                // has must be written even when the cloud copy is newer overall.
                let hasOwnAliases = envelope.settings.passkeyAliases != remote.settings.passkeyAliases
                guard hasOwnAliases || keys.keys.contains(where: { key in
                    let date = envelope.keyDates?[key] ?? envelope.modifiedAt
                    let other = remote.keyDates?[key] ?? remote.modifiedAt
                    return date > other || (date == other && (envelope.keyWriters?[key] ?? envelope.writer) > (remote.keyWriters?[key] ?? remote.writer))
                }) else { return }
            }
            var raw = try JSONSerialization.jsonObject(with: JSONEncoder().encode(envelope)) as! [String: Any]
            var values = raw["settings"] as! [String: Any]
            for (key, value) in unknownValues where values[key] == nil { values[key] = value }
            raw["settings"] = values
            let encoded = try JSONSerialization.data(withJSONObject: raw)
            store.set(encoded, forKey: Self.cloudKey)
            lastRemoteSettings = encoded
        } catch { fail(.invalidRemoteSettings) }
    }

    private func fail(_ error: SettingsSyncError) {
        self.error = error
        logger.error("Non-secret settings synchronization failed")
        onChange?()
    }
}
