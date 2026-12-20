import Foundation
import os

// MARK: - Never lock

/// Security goal: none is added here; the user gives one up on purpose. With "Never lock" on, the
/// 64-byte vault key stays in this device's Keychain without a biometric or password gate, so
/// anyone who can use this unlocked device and this user account can open the vault.
///
/// What still protects the key: the entry is `WhenUnlockedThisDeviceOnly` (encrypted while the
/// device is locked, never in iCloud Keychain, not restorable to another device) and readable only
/// by apps of this team's access group. No algorithm is involved: it is the key `currentKeys()`
/// returns, stored like the biometric copy but without `.biometryCurrentSet`.
///
/// Intentional limits: off by default, per account and never synced; an explicit lock deletes the
/// key (not just a flag), so a vault locked by hand has no openable copy at rest. Switching accounts
/// is not such a lock: the other account keeps its key, so coming back does not ask. Sign-out deletes both
/// entries through `accountEntrySuffixes`.
extension AuthRepositoryImpl {
    static let neverLockEntry = "neverLock"
    static let neverLockKeyEntry = "neverLockKey"

    private var activeUserID: String? {
        (try? keychain.read(key: KeychainKey.activeUserId)).flatMap { String(data: $0, encoding: .utf8) }
    }

    var neverLockEnabled: Bool {
        guard let userId = activeUserID else { return false }
        // Asked at every automatic lock check, so the answer is kept per account.
        if let cached = neverLockState, cached.userId == userId { return cached.enabled }
        let enabled: Bool
        do { enabled = try keychain.read(key: KeychainKey.user(userId, Self.neverLockEntry)) == Data("1".utf8) }
        catch KeychainError.itemNotFound { enabled = false }
        catch { return false } // Not cached: the Keychain may only be unavailable for now.
        neverLockState = (userId, enabled)
        return enabled
    }

    var canUnlockAutomatically: Bool {
        guard neverLockEnabled, let userId = activeUserID, !automaticUnlockPaused.contains(userId),
              var key = try? keychain.read(key: KeychainKey.user(userId, Self.neverLockKeyEntry)) else { return false }
        key.wipe()
        return true
    }

    func setNeverLock(_ enabled: Bool) async throws {
        guard let userId = activeUserID else { throw AuthError.biometricUnavailable }
        if enabled {
            try await storeNeverLockKey(for: userId)
            do { try keychain.write(data: Data("1".utf8), key: KeychainKey.user(userId, Self.neverLockEntry)) } catch {
                // Without the choice nothing would ever remove the key again.
                try deleteNeverLockEntry(Self.neverLockKeyEntry, userId: userId)
                throw error
            }
            neverLockState = (userId, true)
            logger.info("Never lock enabled")
        } else {
            // The key first: if the second delete fails, no openable copy is left behind.
            try deleteNeverLockEntry(Self.neverLockKeyEntry, userId: userId)
            try deleteNeverLockEntry(Self.neverLockEntry, userId: userId)
            neverLockState = (userId, false)
            logger.info("Never lock disabled")
        }
        NotificationCenter.default.post(name: .neverLockDidChange, object: nil)
    }

    func pauseAutomaticUnlock() throws {
        guard let userId = activeUserID else { return }
        automaticUnlockPaused.insert(userId)
        try deleteNeverLockEntry(Self.neverLockKeyEntry, userId: userId)
    }

    func resumeAutomaticUnlock() async throws {
        guard neverLockEnabled, let userId = activeUserID, await crypto.isUnlocked else { return }
        try await storeNeverLockKey(for: userId)
    }

    func unlockAutomatically() async throws -> Account {
        let generation = unlockGeneration
        guard neverLockEnabled, let userId = activeUserID, !automaticUnlockPaused.contains(userId),
              let account = storedAccount() else {
            throw AuthError.biometricItemNotFound
        }
        var data = try keychain.read(key: KeychainKey.user(userId, Self.neverLockKeyEntry))
        defer { data.wipe() }
        guard var keys = CryptoKeys(data: data) else {
            logger.error("The stored never-lock key has an invalid format and was removed")
            try pauseAutomaticUnlock()
            throw AuthError.biometricItemNotFound
        }
        defer { keys.encryptionKey.wipe(); keys.macKey.wipe() }
        guard generation == unlockGeneration, !Task.isCancelled else { throw SyncError.sessionChanged }
        await crypto.unlockWith(keys: keys)
        guard generation == unlockGeneration, !Task.isCancelled else {
            await crypto.lockVault()
            throw SyncError.sessionChanged
        }
        try await restoreAPIClient(for: account, userId: userId, generation: generation)
        logger.info("Vault opened without a prompt: never lock is on")
        NotificationCenter.default.post(name: .vaultDidUnlock, object: nil)
        return account
    }

    private func storeNeverLockKey(for userId: String) async throws {
        let generation = unlockGeneration
        guard await crypto.isUnlocked else { throw AuthError.biometricUnavailable }
        var data = try await crypto.currentKeys().toData()
        defer { data.wipe() }
        // A lock or account switch during the awaits must not leave a key behind.
        guard generation == unlockGeneration, activeUserID == userId else { throw SyncError.sessionChanged }
        try keychain.write(data: data, key: KeychainKey.user(userId, Self.neverLockKeyEntry))
        automaticUnlockPaused.remove(userId)
    }

    private func deleteNeverLockEntry(_ entry: String, userId: String) throws {
        do { try keychain.delete(key: KeychainKey.user(userId, entry)) }
        catch KeychainError.itemNotFound { /* Already gone: the wanted end state. */ }
    }
}
