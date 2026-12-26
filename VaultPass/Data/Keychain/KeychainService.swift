import Foundation
import Darwin
import Security
import os.log

// MARK: - Errors

/// Errors that can be thrown by KeychainService operations.
nonisolated enum KeychainError: Error, Equatable, LocalizedError {
    /// No item exists for the requested key.
    case itemNotFound
    /// The Keychain returned an unexpected status code.
    case unexpectedStatus(OSStatus)
    /// macOS denied access to saved items without asking (prompts are suppressed), usually
    /// because a differently signed build created them.
    case securityUpdateRequired
    /// Sign-out could not verify that every credential item was removed.
    case credentialsRemain
    /// Another VaultPass process changed the saved session during a merge.
    case concurrentSessionChange
    /// Keychain returned data in an unexpected format.
    case invalidData

    /// Shown in the sign-in and Settings error notices.
    var errorDescription: String? {
        switch self {
        case .itemNotFound:
            return "Saved sign-in data was not found. Sign in again."
        case .unexpectedStatus(let status):
            let detail = (SecCopyErrorMessageString(status, nil) as String?) ?? "status \(status)"
            return "The keychain could not be used (\(detail))."
        case .securityUpdateRequired:
            return "macOS denied VaultPass access to its saved sign-in data, usually after an update with a different signature. Open Keychain Access, delete the items named “com.vaultpass”, then sign in again."
        case .credentialsRemain:
            return "Some saved sign-in data could not be removed from the keychain. Delete the items named “com.vaultpass” in Keychain Access."
        case .concurrentSessionChange:
            return "Another VaultPass window or extension changed the saved session. Try again."
        case .invalidData:
            return "Saved sign-in data is damaged. Sign in again."
        }
    }

    /// Statuses meaning "would need to ask the user", returned while prompts are suppressed.
    static func isDenied(_ status: OSStatus) -> Bool {
        status == errSecInteractionNotAllowed || status == errSecAuthFailed || status == errSecUserCanceled
    }
}

/// Injectable Security.framework boundary; production calls preserve native authorization.
nonisolated protocol SecItemClient {
    func copyMatching(_ query: [CFString: Any]) -> (OSStatus, AnyObject?)
    func add(_ attributes: [CFString: Any]) -> OSStatus
    func update(_ query: [CFString: Any], attributes: [CFString: Any]) -> OSStatus
    func delete(_ query: [CFString: Any]) -> OSStatus
    func withoutInteraction<T>(_ body: () throws -> T) throws -> T
}

nonisolated extension SecItemClient {
    func withoutInteraction<T>(_ body: () throws -> T) throws -> T { try body() }
}

nonisolated struct SystemSecItemClient: SecItemClient {
    // SecKeychain.h documents this switch for legacy keychain interaction. The
    // SecItem authentication-UI keys only reliably cover the modern stack. This
    // deprecated switch is process-global: serialize our migration windows and
    // restore the prior value even on failure. Unrelated Security clients may
    // receive interaction-not-allowed during this short synchronous window.
    private static let interactionLock = NSRecursiveLock()
    func withoutInteraction<T>(_ body: () throws -> T) throws -> T {
        #if !os(macOS)
        // The switch belongs to the legacy keychain, which only macOS has.
        return try body()
        #else
        Self.interactionLock.lock()
        defer { Self.interactionLock.unlock() }
        var allowed = DarwinBoolean(false)
        let status = SecKeychainGetUserInteractionAllowed(&allowed)
        guard status == errSecSuccess else { throw KeychainError.unexpectedStatus(status) }
        let disabled = SecKeychainSetUserInteractionAllowed(false)
        guard disabled == errSecSuccess else { throw KeychainError.unexpectedStatus(disabled) }
        defer {
            let restored = SecKeychainSetUserInteractionAllowed(allowed.boolValue)
            if restored != errSecSuccess {
                Logger(subsystem: "com.vaultpass", category: "KeychainService").error("Interaction policy restore failed: \(restored)")
            }
        }
        return try body()
        #endif
    }

    /// Security goal: iOS has a single keychain and ignores `kSecUseDataProtectionKeychain`.
    /// The migration and sign-in clean-up above ask for the legacy keychain by passing `false`;
    /// on iOS that query would match, and then delete, the live session. Such queries
    /// therefore never reach the system here: the legacy keychain is reported as empty.
    private static func targetsMissingLegacyKeychain(_ query: [CFString: Any]) -> Bool {
        #if os(macOS)
        false
        #else
        query[kSecUseDataProtectionKeychain] as? Bool == false
        #endif
    }

    // Every real SecItem call passes through these four, so they are where a fixture run
    // that was wired to the real keychain by mistake is stopped (see `FixtureIsolation`).
    func copyMatching(_ query: [CFString: Any]) -> (OSStatus, AnyObject?) {
        FixtureIsolation.assertRealKeychainAllowed()
        if Self.targetsMissingLegacyKeychain(query) { return (errSecItemNotFound, nil) }
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        return (status, result)
    }
    func add(_ attributes: [CFString: Any]) -> OSStatus {
        FixtureIsolation.assertRealKeychainAllowed()
        if Self.targetsMissingLegacyKeychain(attributes) { return errSecNotAvailable }
        return SecItemAdd(attributes as CFDictionary, nil)
    }
    func update(_ query: [CFString: Any], attributes: [CFString: Any]) -> OSStatus {
        FixtureIsolation.assertRealKeychainAllowed()
        if Self.targetsMissingLegacyKeychain(query) { return errSecItemNotFound }
        return SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
    }
    func delete(_ query: [CFString: Any]) -> OSStatus {
        FixtureIsolation.assertRealKeychainAllowed()
        if Self.targetsMissingLegacyKeychain(query) { return errSecItemNotFound }
        return SecItemDelete(query as CFDictionary)
    }
}

/// Moves one requested account without enumerating secrets or weakening its protection.
/// Uses Apple's SecItem APIs: copy, add, read-back verification, then delete.
/// A duplicate destination is never overwritten; mismatches and failures retain the
/// legacy item. Biometric callers supply access control instead of accessibility,
/// plus the evaluated LAContext for both reads. Legacy source reads suppress UI;
/// unreadable legacy credentials require fresh sign-in or biometric re-enrollment.
nonisolated enum KeychainMigration {
    static func read(client: any SecItemClient, query: [CFString: Any], importConsolidated: Bool = false,
                     protection: () throws -> [CFString: Any]) throws -> Data {
        let (status, result) = client.copyMatching(query)
        if status == errSecSuccess {
            guard let data = result as? Data else { throw KeychainError.invalidData }
            return data
        }
        guard status == errSecItemNotFound else {
            throw KeychainError.unexpectedStatus(status)
        }
        guard query[kSecUseDataProtectionKeychain] as? Bool == true else {
            throw KeychainError.itemNotFound
        }
        if importConsolidated {
        var consolidated = query
        consolidated[kSecUseDataProtectionKeychain] = false
        consolidated[kSecAttrAccount] = "bw.macos:session-v1"
        let (fallbackStatus, fallbackResult) = try client.withoutInteraction { client.copyMatching(consolidated) }
        if fallbackStatus == errSecSuccess {
            struct Fallback: Decodable { let version: Int; let values: [String: Data] }
            guard let data = fallbackResult as? Data else { throw KeychainError.invalidData }
            let value = try JSONDecoder().decode(Fallback.self, from: data)
            guard value.version == 1 else { throw KeychainError.invalidData }
            if let account = query[kSecAttrAccount] as? String, let secret = value.values[account] {
                var attributes = query
                attributes.removeValue(forKey: kSecMatchLimit)
                attributes.removeValue(forKey: kSecReturnData)
                attributes.merge(try protection()) { _, new in new }
                attributes[kSecValueData] = secret
                let added = client.add(attributes)
                guard added == errSecSuccess || added == errSecDuplicateItem else { throw KeychainError.unexpectedStatus(added) }
                let (verified, copy) = client.copyMatching(query)
                guard verified == errSecSuccess, copy as? Data == secret else { throw KeychainError.invalidData }
                // The requested value is already copied and verified. Importing the rest is
                // best effort: the consolidated item is deleted only after every value is
                // verified, so a failure leaves it in place for the next read.
                do { try client.withoutInteraction {
                    for (account, value) in value.values {
                        var destination = query
                        destination[kSecAttrAccount] = account
                        let (existingStatus, existing) = client.copyMatching(destination)
                        if existingStatus == errSecItemNotFound {
                            var attributes = destination
                            attributes.removeValue(forKey: kSecMatchLimit)
                            attributes.removeValue(forKey: kSecReturnData)
                            attributes.merge(try protection()) { _, new in new }
                            attributes[kSecValueData] = value
                            let added = client.add(attributes)
                            guard added == errSecSuccess else { throw KeychainError.unexpectedStatus(added) }
                        } else {
                            guard existingStatus == errSecSuccess, existing as? Data == value else { throw KeychainError.invalidData }
                        }
                        let (verified, copy) = client.copyMatching(destination)
                        guard verified == errSecSuccess, copy as? Data == value else { throw KeychainError.invalidData }
                    }
                    var deletion = consolidated
                    deletion.removeValue(forKey: kSecMatchLimit)
                    deletion.removeValue(forKey: kSecReturnData)
                    let removed = client.delete(deletion)
                    guard removed == errSecSuccess || removed == errSecItemNotFound else { throw KeychainError.unexpectedStatus(removed) }
                } } catch {
                    Logger(subsystem: "com.vaultpass", category: "KeychainService")
                        .error("Consolidated session import incomplete; it stays in place: \(String(describing: error), privacy: .public)")
                }
                return secret
            }
            throw KeychainError.itemNotFound
        }
        if KeychainError.isDenied(fallbackStatus) { throw KeychainError.securityUpdateRequired }
        if fallbackStatus != errSecItemNotFound { throw KeychainError.unexpectedStatus(fallbackStatus) }
        }
        var legacyQuery = query
        legacyQuery[kSecUseDataProtectionKeychain] = false
        let (legacyStatus, legacyResult) = try client.withoutInteraction {
            client.copyMatching(legacyQuery)
        }
        guard legacyStatus != errSecItemNotFound else { throw KeychainError.itemNotFound }
        guard legacyStatus == errSecSuccess else {
            if legacyStatus == errSecInteractionNotAllowed || legacyStatus == errSecAuthFailed || legacyStatus == errSecUserCanceled {
                throw KeychainError.securityUpdateRequired
            }
            throw KeychainError.unexpectedStatus(legacyStatus)
        }
        guard let data = legacyResult as? Data else { throw KeychainError.invalidData }
        var attributes = query
        attributes.removeValue(forKey: kSecMatchLimit)
        attributes.removeValue(forKey: kSecReturnData)
        attributes.merge(try protection()) { _, new in new }
        attributes[kSecValueData] = data
        let addStatus = client.add(attributes)
        guard addStatus == errSecSuccess || addStatus == errSecDuplicateItem else {
            throw KeychainError.unexpectedStatus(addStatus)
        }
        let (verifyStatus, verifiedResult) = client.copyMatching(query)
        guard verifyStatus == errSecSuccess else {
            throw KeychainError.unexpectedStatus(verifyStatus)
        }
        guard let verified = verifiedResult as? Data, verified == data else {
            throw KeychainError.invalidData
        }
        legacyQuery.removeValue(forKey: kSecReturnData)
        legacyQuery.removeValue(forKey: kSecMatchLimit)
        // The copy is verified, so a failed delete must not fail the read and drop the
        // session; the leftover is removed at the next sign-in or sign-out. Suppressed so
        // that removing an item created by another build never asks for a password.
        let deleteStatus = (try? client.withoutInteraction { client.delete(legacyQuery) }) ?? errSecNotAvailable
        if deleteStatus != errSecSuccess && deleteStatus != errSecItemNotFound {
            Logger(subsystem: "com.vaultpass", category: "KeychainService")
                .error("Migrated item left in the legacy keychain: status \(deleteStatus)")
        }
        return verified
    }
}

// MARK: - Protocol

/// Provides read, write, and delete access to the macOS Keychain.
///
/// Keys are stored as generic passwords (`kSecClassGenericPassword`) scoped to the
/// `com.vaultpass` service, accessible only when the device is unlocked and
/// not backed up to iCloud (`kSecAttrAccessibleWhenUnlockedThisDeviceOnly`).
///
/// All operations are synchronous and throw `KeychainError` on failure.
nonisolated protocol KeychainService {
    /// Write `data` for `key`, replacing any existing value.
    func write(data: Data, key: String) throws
    /// Read and return the data stored for `key`.
    /// - Throws: `KeychainError.itemNotFound` if no item exists.
    func read(key: String) throws -> Data
    /// Delete the item for `key`.  No-ops silently when the item does not exist.
    func delete(key: String) throws
    func reloadSession()
}

nonisolated extension KeychainService {
    func reloadSession() {}
}

// MARK: - Implementation

/// Concrete Keychain implementation using Security.framework SecItem APIs.
///
/// Items are stored as generic passwords (`kSecClassGenericPassword`) in the
/// **data protection keychain** (`kSecUseDataProtectionKeychain: true`), which uses
/// entitlement-based access control instead of per-binary code-signature ACLs.
/// This means any build signed with the same Team ID and the `keychain-access-groups`
/// entitlement can read existing items — eliminating the keychain password prompts
/// that appear on every new debug build when using the legacy login keychain.
///
/// Each item carries:
/// - `kSecAttrService`: `"com.vaultpass"` — scopes items to this app.
/// - `kSecAttrAccount`: caller-provided `key` — allows multiple distinct items.
/// - `kSecAttrAccessible`: `kSecAttrAccessibleWhenUnlockedThisDeviceOnly` — secrets
///   are available only while the device is unlocked and are not backed up to iCloud
///   or migrated to new devices (per Bitwarden Security Whitepaper §5: Keychain Storage).
/// - `kSecUseDataProtectionKeychain`: `true` — opts into the modern keychain stack;
///   the access group is inferred from the first entry in the `keychain-access-groups`
///   entitlement (`$(AppIdentifierPrefix)us.myong.vaultpass`).
// All mutable session and metadata access uses the recursive locks below.
// The injected Security client is called only while those locks are held.
nonisolated final class KeychainServiceImpl: KeychainService, @unchecked Sendable {

    private let service = "com.vaultpass"
    private let logger = Logger(subsystem: "com.vaultpass", category: "KeychainService")

    /// When `true`, routes all queries through the modern data protection keychain
    /// (`kSecUseDataProtectionKeychain`), which requires the `keychain-access-groups`
    /// entitlement. Auto-detected at init: unsigned builds (e.g. Homebrew) receive
    /// `false` and fall back to the legacy login keychain.
    /// Pass an explicit value in tests to bypass the probe.
    private let useDataProtectionKeychain: Bool

    private let client: any SecItemClient
    private let defaults: UserDefaults
    private let signedOutKey = "vaultpass.session.signedOut"
    private let installationKey = "vaultpass.installationIdentifier"

    // The fallback session cache below includes secrets; this separate dictionary
    // caches only launch metadata on the data-protection path.
    private let metadataLock = NSRecursiveLock()
    private var metadata: [String: Data] = [:]
    private func cachesMetadata(_ key: String) -> Bool {
        key == KeychainKey.activeUserId || key == KeychainKey.deviceIdentifier ||
        ["email", "name", "serverEnvironment"].contains(key.split(separator: ":").last.map(String.init) ?? "")
    }

    nonisolated private struct Envelope: Codable {
        var version = 1
        var values: [String: Data]
    }
    nonisolated private final class SessionCache: @unchecked Sendable {
        let lock = NSRecursiveLock()
        var envelope: Envelope?
        var failure: KeychainError?
        var attempted = false
    }
    private static let processCache = SessionCache()
    private var sessionCache = SessionCache()
    private var revision: Data?
    private let lockDirectory: URL?
    private var envelope: Envelope? {
        get { sessionCache.envelope }
        set { sessionCache.envelope = newValue }
    }
    private var loadFailure: KeychainError? {
        get { sessionCache.failure }
        set { sessionCache.failure = newValue }
    }
    private static let securityFlagLock = NSLock()
    nonisolated(unsafe) private static var securityFlag = false
    static var securityUpdateRequired: Bool {
        get { securityFlagLock.withLock { securityFlag } }
        set { securityFlagLock.withLock { securityFlag = newValue } }
    }
    private var attemptedLoad: Bool {
        get { sessionCache.attempted }
        set { sessionCache.attempted = newValue }
    }
    private static let consolidatedAccount = "bw.macos:session-v1"

    // Security tradeoff: the login fallback retains the session dictionary
    // (tokens and encrypted user key included). These values were already read
    // into repository memory during launch/unlock. Sign-out deletes this item
    // and clears the cache; the preferred DP path continues to use per-key items.
    private func loadEnvelope(lockHeld: Bool = false) throws -> Envelope {
        if let loadFailure { throw loadFailure }
        if let envelope { return envelope }
        if attemptedLoad { return Envelope(values: [:]) }
        attemptedLoad = true
        var query = baseQuery(for: Self.consolidatedAccount)
        query[kSecReturnData] = true
        query[kSecReturnAttributes] = true
        query[kSecMatchLimit] = kSecMatchLimitOne
        let (status, result) = try client.withoutInteraction { client.copyMatching(query) }
        do {
            if status == errSecSuccess {
                guard let data = (result as? [String: Any])?[kSecValueData as String] as? Data ?? result as? Data,
                      let decoded = try? JSONDecoder().decode(Envelope.self, from: data),
                      decoded.version == 1 else { throw KeychainError.invalidData }
                // Installation identity is not authentication material: it cannot
                // unlock a vault or authorize a request. Import once into defaults
                // so deleting unreadable credentials never changes device identity.
                if defaults.data(forKey: installationKey) == nil,
                   let device = decoded.values[KeychainKey.deviceIdentifier] {
                    defaults.set(device, forKey: installationKey)
                }
                envelope = decoded
                revision = (result as? [String: Any])?[kSecAttrGeneric as String] as? Data
                return decoded
            }
            if [errSecInteractionNotAllowed, errSecAuthFailed, errSecUserCanceled].contains(status) { throw KeychainError.securityUpdateRequired }
            guard status == errSecItemNotFound else { throw KeychainError.unexpectedStatus(status) }
            let migrationFD = lockHeld ? nil : try mutationLock()
            defer { if let migrationFD { flock(migrationFD, LOCK_UN); close(migrationFD) } }
            // Password enumeration supports attributes only on macOS. Read each
            // matching account separately within the same UI suppression window.
            // No legacy item is removed until the entire copy is verified.
            return try client.withoutInteraction {
                var legacyQuery = baseQuery(for: Self.consolidatedAccount)
                legacyQuery.removeValue(forKey: kSecAttrAccount)
                legacyQuery[kSecMatchLimit] = kSecMatchLimitAll
                legacyQuery[kSecReturnAttributes] = true
                legacyQuery[kSecUseAuthenticationUI] = kSecUseAuthenticationUIFail
                let (legacyStatus, result) = client.copyMatching(legacyQuery)
                if legacyStatus == errSecItemNotFound {
                    let empty = Envelope(values: [:]); envelope = empty; return empty
                }
                guard legacyStatus == errSecSuccess else {
                    if [errSecInteractionNotAllowed, errSecAuthFailed, errSecUserCanceled].contains(legacyStatus) {
                        throw KeychainError.securityUpdateRequired
                    }
                    throw KeychainError.unexpectedStatus(legacyStatus)
                }
                guard let items = result as? [[String: Any]] else { throw KeychainError.invalidData }
                var values: [String: Data] = [:]
                for item in items {
                    if let key = item[kSecAttrAccount as String] as? String,
                       key.hasPrefix("bw.macos:"), key != Self.consolidatedAccount {
                        var single = baseQuery(for: key)
                        single[kSecReturnData] = true
                        single[kSecMatchLimit] = kSecMatchLimitOne
                        let (status, result) = client.copyMatching(single)
                        guard status == errSecSuccess else {
                            if [errSecInteractionNotAllowed, errSecAuthFailed, errSecUserCanceled].contains(status) {
                                throw KeychainError.securityUpdateRequired
                            }
                            throw KeychainError.unexpectedStatus(status)
                        }
                        guard let data = result as? Data else { throw KeychainError.invalidData }
                        values[key] = data
                    }
                }
                let migrated = Envelope(values: values)
                if !values.isEmpty {
                    try persistEnvelope(migrated)
                    let (verified, copy) = client.copyMatching(query)
                    guard verified == errSecSuccess, let data = (copy as? [String: Any])?[kSecValueData as String] as? Data ?? copy as? Data,
                          (try? JSONDecoder().decode(Envelope.self, from: data))?.values == values else {
                        let removed = client.delete(baseQuery(for: Self.consolidatedAccount))
                        envelope = nil
                        guard removed == errSecSuccess || removed == errSecItemNotFound else {
                            throw KeychainError.unexpectedStatus(removed)
                        }
                        throw KeychainError.invalidData
                    }
                    // The consolidated copy is verified: failing to remove an old per-key item
                    // must not make the session unreadable. Leftovers go at the next sign-in.
                    for key in values.keys {
                        let deleted = client.delete(baseQuery(for: key))
                        if deleted != errSecSuccess && deleted != errSecItemNotFound {
                            logger.error("Legacy session item not removed after migration: status \(deleted)")
                        }
                    }
                }
                envelope = migrated
                return migrated
            }
        } catch let error as KeychainError {
            loadFailure = error
            if error == .securityUpdateRequired { Self.securityUpdateRequired = true }
            throw error
        }
    }

    // Serialize read/merge/update with the provider through the shared group.
    // An unprovisioned extension cannot safely share the fallback, so it fails
    // closed rather than writing an independent snapshot over the app's values.
    private func mutationLock() throws -> Int32? {
        let shared = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: "group.us.myong.vaultpass")
        var candidates = lockDirectory.map { [$0] } ?? shared.map { [$0] } ?? []
        if lockDirectory == nil, Bundle.main.bundleURL.pathExtension != "appex" {
            candidates.append(FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("VaultPass"))
        }
        for directory in candidates {
            do { try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true) }
            catch { logger.error("Lock directory unavailable"); continue }
            let fd = open(directory.appendingPathComponent("vaultpass-session.lock").path, O_CREAT | O_RDWR | O_NOFOLLOW, S_IRUSR | S_IWUSR)
            guard fd >= 0 else { continue }
            // Fail promptly under contention; never wait indefinitely on another process.
            guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
                close(fd)
                throw KeychainError.unexpectedStatus(errSecNotAvailable)
            }
            return fd
        }
        throw KeychainError.unexpectedStatus(errSecIO)
    }

    /// Call at the start of every extension request before reading account state.
    func reloadSession() {
        sessionCache.lock.lock()
        defer { sessionCache.lock.unlock() }
        envelope = nil
        loadFailure = nil
        attemptedLoad = false
        metadataLock.lock()
        metadata.removeAll()
        metadataLock.unlock()
    }

    private func refreshForMerge() throws {
        guard attemptedLoad, loadFailure == nil else { return }
        try client.withoutInteraction {
            var query = baseQuery(for: Self.consolidatedAccount)
            query[kSecReturnData] = true
            query[kSecMatchLimit] = kSecMatchLimitOne
            let (status, result) = client.copyMatching(query)
            if status == errSecItemNotFound { envelope = Envelope(values: [:]); return }
            if [errSecInteractionNotAllowed, errSecAuthFailed, errSecUserCanceled].contains(status), envelope != nil {
                var attributes = baseQuery(for: Self.consolidatedAccount)
                attributes[kSecReturnAttributes] = true
                attributes[kSecMatchLimit] = kSecMatchLimitOne
                let (checked, result) = client.copyMatching(attributes)
                guard checked == errSecSuccess, let dictionary = result as? [String: Any],
                      let current = dictionary[kSecAttrGeneric as String] as? Data,
                      current == revision else { throw KeychainError.unexpectedStatus(errSecNotAvailable) }
                return
            }
            guard status == errSecSuccess else { throw KeychainError.unexpectedStatus(status) }
            guard let data = result as? Data,
                  let decoded = try? JSONDecoder().decode(Envelope.self, from: data),
                  decoded.version == 1 else {
                // The attribute generation is written atomically with the payload.
                // Only our exact known generation permits recovery from memory.
                let known = revision
                try captureRevision()
                let current = revision
                revision = known
                guard envelope != nil, known != nil, current == known else {
                    throw KeychainError.concurrentSessionChange
                }
                return
            }
            envelope = decoded
            try captureRevision()
        }
    }

    private func captureRevision() throws {
        try client.withoutInteraction {
            var query = baseQuery(for: Self.consolidatedAccount)
            query[kSecReturnAttributes] = true
            query[kSecMatchLimit] = kSecMatchLimitOne
            let (status, result) = client.copyMatching(query)
            guard status == errSecSuccess else { throw KeychainError.unexpectedStatus(status) }
            revision = (result as? [String: Any])?[kSecAttrGeneric as String] as? Data
        }
    }

    private func removeLegacyItems() throws {
        try client.withoutInteraction {
            var query = baseQuery(for: Self.consolidatedAccount)
            query[kSecUseDataProtectionKeychain] = false
            query.removeValue(forKey: kSecAttrAccount)
            query[kSecReturnAttributes] = true
            query[kSecMatchLimit] = kSecMatchLimitAll
            let (status, result) = client.copyMatching(query)
            if status == errSecItemNotFound { return }
            guard status == errSecSuccess else { throw KeychainError.unexpectedStatus(status) }
            guard let items = result as? [[String: Any]] else { throw KeychainError.invalidData }
            for item in items {
                guard let key = item[kSecAttrAccount as String] as? String,
                      key.hasPrefix("bw.macos:"), key != Self.consolidatedAccount,
                      key != KeychainKey.deviceIdentifier else { continue }
                var deletion = baseQuery(for: key)
                deletion[kSecUseDataProtectionKeychain] = false
                let removed = client.delete(deletion)
                guard removed == errSecSuccess || removed == errSecItemNotFound else {
                    throw KeychainError.unexpectedStatus(removed)
                }
            }
        }
    }

    private func persistEnvelope(_ value: Envelope, freshSignIn: Bool = false) throws {
        if defaults.data(forKey: installationKey) == nil, let device = value.values[KeychainKey.deviceIdentifier] {
            defaults.set(device, forKey: installationKey)
        }
        let data = try JSONEncoder().encode(value)
        let query = baseQuery(for: Self.consolidatedAccount)
        let nextRevision = Data(UUID().uuidString.utf8)
        // Every mutation runs with prompts suppressed: writes happen right after the master
        // password was typed (sign-in, unlock, token refresh), and a login-keychain password
        // dialog then must never appear. A denied write is reported, not retried with UI.
        var status = try client.withoutInteraction { client.update(query, attributes: [kSecValueData: data, kSecAttrGeneric: nextRevision]) }
        if freshSignIn, KeychainError.isDenied(status) {
            // The blocked item belongs to another build. A fresh sign-in may replace it if
            // macOS lets us remove it silently; its values are superseded by this sign-in.
            let removed = try client.withoutInteraction { client.delete(query) }
            guard removed == errSecSuccess || removed == errSecItemNotFound else {
                throw KeychainError.securityUpdateRequired
            }
            status = errSecItemNotFound
        }
        if status == errSecItemNotFound {
            var attributes = query
            attributes[kSecValueData] = data
            attributes[kSecAttrGeneric] = nextRevision
            attributes[kSecAttrAccessible] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            status = try client.withoutInteraction { client.add(attributes) }
        }
        if KeychainError.isDenied(status) { throw KeychainError.securityUpdateRequired }
        guard status == errSecSuccess else { throw KeychainError.unexpectedStatus(status) }
        envelope = value
        revision = nextRevision
    }

    init(useDataProtectionKeychain: Bool? = nil, client: any SecItemClient = SystemSecItemClient(), lockDirectory: URL? = nil, defaults: UserDefaults? = nil) {
        self.defaults = defaults ?? (client is SystemSecItemClient ? AppDefaults.store : AppDefaults.ephemeral())
        self.client = client
        self.lockDirectory = lockDirectory ?? (client is SystemSecItemClient ? nil : FileManager.default.temporaryDirectory.appendingPathComponent("vaultpass-lock-tests-\(UUID().uuidString)"))
        if client is SystemSecItemClient { sessionCache = Self.processCache }
        if let explicit = useDataProtectionKeychain {
            self.useDataProtectionKeychain = explicit
            return
        }
        #if !os(macOS)
        // Only macOS has a legacy keychain to fall back to. Probing would also pick that
        // fallback whenever the app starts while the device is locked.
        self.useDataProtectionKeychain = true
        #else
        // Probe whether the data protection keychain is *writable*. Unsigned builds
        // (Homebrew, teamless local builds) lack the `keychain-access-groups`
        // entitlement and must fall back to the legacy login keychain — #60.
        //
        // The probe must be a write, not a read: as of macOS 26.5,
        // SecItemCopyMatching no longer enforces the entitlement and returns
        // errSecItemNotFound where SecItemAdd fails with -34018
        // (errSecMissingEntitlement). A read probe therefore arms the
        // data-protection path on unsigned builds and the first real write —
        // storing the device identifier during sign-in — fails with the exact
        // error #60 was meant to prevent.
        //
        // The probe item mirrors the attributes of real writes (same service and
        // kSecAttrAccessible) so it exercises the same policy checks, and is
        // deleted immediately on success.
        var probe: [CFString: Any] = [
            kSecClass:                     kSecClassGenericPassword,
            kSecAttrService:               "com.vaultpass",
            kSecAttrAccount:               "__entitlement-probe__",
            kSecAttrAccessible:            kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
            kSecUseDataProtectionKeychain: true,
            kSecValueData:                 Data("probe".utf8),
        ]
        let status = client.add(probe)
        // Only known-good statuses confirm the entitlement: errSecSuccess, or
        // errSecDuplicateItem from a probe item a previous crashed run left behind.
        // Any other code (e.g. errSecInteractionNotAllowed while the keychain is
        // locked) selects the legacy fallback rather than risking -34018 on real
        // writes.
        let entitled = (status == errSecSuccess || status == errSecDuplicateItem)
        self.useDataProtectionKeychain = entitled
        if entitled {
            probe[kSecValueData] = nil
            let deleteStatus = client.delete(probe)
            if deleteStatus != errSecSuccess {
                logger.error("Failed to delete entitlement probe item: status \(deleteStatus)")
            }
        } else {
            logger.info("Data protection keychain unavailable (status \(status)) — falling back to login keychain")
        }
        #endif
    }

    /// Returns the base Keychain query dictionary for `key`.
    ///
    /// `kSecUseDataProtectionKeychain: true` routes all queries to the modern data
    /// protection keychain. The access group is not set explicitly — for sandboxed apps,
    /// Security.framework automatically uses the first entry in the `keychain-access-groups`
    /// entitlement (`$(AppIdentifierPrefix)us.myong.vaultpass`). Setting it explicitly here
    /// would require embedding the resolved Team ID in source code.
    private func baseQuery(for key: String) -> [CFString: Any] {
        var query: [CFString: Any] = [
            kSecClass:       kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: key,
        ]
        query[kSecUseDataProtectionKeychain] = useDataProtectionKeychain
        return query
    }

    // MARK: Write

    /// Writes `data` for `key` using SecItemAdd, or updates an existing item with SecItemUpdate.
    ///
    /// Uses an upsert pattern: attempt to add first; if `errSecDuplicateItem` is returned,
    /// update the existing item.  This avoids a read-before-write and is the recommended
    /// pattern per Apple's "Storing Keys in the Keychain" technical note.
    func write(data: Data, key: String) throws {
        sessionCache.lock.lock()
        metadataLock.lock()
        defer { metadataLock.unlock(); sessionCache.lock.unlock() }
        metadata.removeValue(forKey: key)
        if key == KeychainKey.deviceIdentifier {
            defaults.set(data, forKey: installationKey)
            return
        }
        if key.hasSuffix(":email"), client is SystemSecItemClient,
           let email = String(data: data, encoding: .utf8) {
            AppDefaults.store.set(email, forKey: "vaultpass.lastSignInEmail")
        }
        if !useDataProtectionKeychain {
            let fd = try mutationLock()
            defer { if let fd { flock(fd, LOCK_UN); close(fd) } }
            if defaults.bool(forKey: signedOutKey) {
                if !attemptedLoad { envelope = Envelope(values: [:]); attemptedLoad = true }
            } else { try refreshForMerge() }
            var value: Envelope
            var freshSignIn = false
            do { value = try client.withoutInteraction { try loadEnvelope(lockHeld: true) } }
            catch let error as KeychainError {
                guard error == .securityUpdateRequired || error == .invalidData ||
                      error == .unexpectedStatus(errSecInteractionNotAllowed) ||
                      error == .unexpectedStatus(errSecAuthFailed) || error == .unexpectedStatus(errSecUserCanceled) else { throw error }
                // A successful fresh authentication may replace the blocked legacy
                // session. Keep old items intact until authentication has completed.
                value = Envelope(values: [:])
                freshSignIn = true
                loadFailure = nil
                Self.securityUpdateRequired = false
            }
            value.values[key] = data
            try persistEnvelope(value, freshSignIn: freshSignIn)
            if key == KeychainKey.activeUserId {
                try removeLegacyItems()
                defaults.set(false, forKey: signedOutKey)
            }
            return
        }
        var query = baseQuery(for: key)
        query[kSecAttrAccessible] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        query[kSecValueData]      = data

        let addStatus = client.add(query)

        if addStatus == errSecSuccess {
            if key == KeychainKey.activeUserId { defaults.set(false, forKey: signedOutKey); Self.securityUpdateRequired = false }
            logger.debug("Keychain write: status \(errSecSuccess)")
            return
        }

        if addStatus == errSecDuplicateItem {
            let updateAttributes: [CFString: Any] = [
                kSecValueData:      data,
                kSecAttrAccessible: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
            ]
            let updateStatus = client.update(baseQuery(for: key), attributes: updateAttributes)
            guard updateStatus == errSecSuccess else {
                logger.error("Keychain error: status \(updateStatus)")
                throw KeychainError.unexpectedStatus(updateStatus)
            }
            if key == KeychainKey.activeUserId { defaults.set(false, forKey: signedOutKey); Self.securityUpdateRequired = false }
            logger.debug("Keychain write: status \(errSecSuccess)")
            return
        }

        logger.error("Keychain error: status \(addStatus)")
        throw KeychainError.unexpectedStatus(addStatus)
    }

    // MARK: Read

    /// Reads and returns the stored data for `key`.
    ///
    /// `kSecMatchLimit: kSecMatchLimitOne` ensures only the first matching item is
    /// returned.  `kSecReturnData: true` requests the raw data blob.
    func read(key: String) throws -> Data {
        sessionCache.lock.lock()
        metadataLock.lock()
        defer { metadataLock.unlock(); sessionCache.lock.unlock() }
        if key == KeychainKey.deviceIdentifier, let device = defaults.data(forKey: installationKey) { return device }
        if defaults.bool(forKey: signedOutKey), !(useDataProtectionKeychain && Self.isTrustPin(key)) { throw KeychainError.itemNotFound }
        if !useDataProtectionKeychain {
            guard let data = try loadEnvelope().values[key] else { throw KeychainError.itemNotFound }
            return data
        }
        if let cached = metadata[key] { return cached }
        var query = baseQuery(for: key)
        query[kSecMatchLimit] = kSecMatchLimitOne
        query[kSecReturnData] = true

        do {
            let data = try KeychainMigration.read(client: client, query: query, importConsolidated: true) {
                [kSecAttrAccessible: kSecAttrAccessibleWhenUnlockedThisDeviceOnly]
            }
            if cachesMetadata(key) { metadata[key] = data }
            return data
        } catch {
            if case KeychainError.unexpectedStatus(let status) = error {
                logger.error("Keychain read/migration failed: status \(status)")
            } else if case KeychainError.invalidData = error {
                logger.error("Keychain read/migration failed: status \(errSecDecode)")
            } else if case KeychainError.securityUpdateRequired = error {
                // Lets the launch screen explain why the saved session is not offered.
                Self.securityUpdateRequired = true
            }
            throw error
        }
    }

    /// Accepted-KDF and organization-key fingerprints. They hold no secret and outlive the last
    /// sign-out: without them the next sign-in would accept a downgraded KDF or a replaced key.
    private static func isTrustPin(_ key: String) -> Bool {
        key.hasPrefix("bw.macos:kdfAccepted:") || (key.hasPrefix("bw.macos:") && key.hasSuffix(":orgKeyPins"))
    }

    // MARK: Delete

    /// Deletes the item for `key`.  If the item does not exist (`errSecItemNotFound`),
    /// this method returns silently — callers do not need to check existence first.
    func delete(key: String) throws {
        sessionCache.lock.lock()
        metadataLock.lock()
        defer { metadataLock.unlock(); sessionCache.lock.unlock() }
        metadata.removeValue(forKey: key)
        if key == KeychainKey.activeUserId {
            // Persist suppression before any fallible deletion. Even a denied
            // delete must never offer the signed-out account on next launch.
            defaults.set(true, forKey: signedOutKey)
            let fd = try mutationLock()
            defer { if let fd { flock(fd, LOCK_UN); close(fd) } }
            if let device = envelope?.values[KeychainKey.deviceIdentifier], defaults.data(forKey: installationKey) == nil {
                defaults.set(device, forKey: installationKey)
            }
            envelope = Envelope(values: [:]); loadFailure = nil; attemptedLoad = true
            metadata.removeAll()
            var failed = false
            try client.withoutInteraction {
                for modern in [false, true] {
                    for account in [Self.consolidatedAccount, KeychainKey.activeUserId] {
                        var query = baseQuery(for: account)
                        query[kSecUseDataProtectionKeychain] = modern
                        let status = client.delete(query)
                        if status != errSecSuccess && status != errSecItemNotFound { failed = true }
                    }
                    var query = baseQuery(for: Self.consolidatedAccount)
                    query[kSecUseDataProtectionKeychain] = modern
                    query.removeValue(forKey: kSecAttrAccount)
                    query[kSecReturnAttributes] = true
                    query[kSecMatchLimit] = kSecMatchLimitAll
                    let (status, result) = client.copyMatching(query)
                    if status == errSecItemNotFound { continue }
                    guard status == errSecSuccess, let items = result as? [[String: Any]] else { failed = true; continue }
                    for item in items {
                        guard let account = item[kSecAttrAccount as String] as? String,
                              account.hasPrefix("bw.macos:"), account != KeychainKey.deviceIdentifier, !Self.isTrustPin(account) else { continue }
                        var deletion = baseQuery(for: account)
                        deletion[kSecUseDataProtectionKeychain] = modern
                        let removed = client.delete(deletion)
                        if removed != errSecSuccess && removed != errSecItemNotFound { failed = true }
                    }
                }
            }
            if failed {
                // A failed delete may have raced another remover. Only report
                // failure if credentials remain, or their absence cannot be verified.
                failed = try client.withoutInteraction {
                    for modern in [false, true] {
                        var query = baseQuery(for: Self.consolidatedAccount)
                        query[kSecUseDataProtectionKeychain] = modern
                        query.removeValue(forKey: kSecAttrAccount)
                        query[kSecReturnAttributes] = true
                        query[kSecMatchLimit] = kSecMatchLimitAll
                        let (status, result) = client.copyMatching(query)
                        if status == errSecItemNotFound { continue }
                        guard status == errSecSuccess, let items = result as? [[String: Any]] else { return true }
                        if items.contains(where: {
                            guard let name = $0[kSecAttrAccount as String] as? String else { return true }
                            return name.hasPrefix("bw.macos:") && name != KeychainKey.deviceIdentifier && !Self.isTrustPin(name)
                        }) { return true }
                    }
                    return false
                }
            }
            if failed { throw KeychainError.credentialsRemain }
            return
        }
        if !useDataProtectionKeychain {
            let fd = try mutationLock()
            defer { if let fd { flock(fd, LOCK_UN); close(fd) } }
            try refreshForMerge()
            var value = try client.withoutInteraction { try loadEnvelope(lockHeld: true) }
            value.values.removeValue(forKey: key)
            try persistEnvelope(value)
            return
        }
        let status = client.delete(baseQuery(for: key))
        switch status {
        case errSecSuccess, errSecItemNotFound:
            logger.debug("Keychain delete: status \(errSecSuccess)")
            return
        default:
            logger.error("Keychain error: status \(status)")
            throw KeychainError.unexpectedStatus(status)
        }
    }
}

// Read the launch snapshot on the concurrent executor using the same locked service.
@concurrent
func loadLaunchAccount(from keychain: any KeychainService & Sendable) async -> Account? {
    do {
        let userID = String(decoding: try keychain.read(key: KeychainKey.activeUserId), as: UTF8.self)
        let email = String(decoding: try keychain.read(key: KeychainKey.user(userID, "email")), as: UTF8.self)
        let name = (try? keychain.read(key: KeychainKey.user(userID, "name"))).map { String(decoding: $0, as: UTF8.self) }
        let environment = try JSONDecoder().decode(ServerEnvironment.self, from: keychain.read(key: KeychainKey.user(userID, "serverEnvironment")))
        return Account(userId: userID, email: email, name: name, serverEnvironment: environment)
    } catch { return nil }
}
