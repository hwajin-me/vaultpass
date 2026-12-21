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
        // "Fill without verification": from here AutoFill may answer without a prompt.
        await refreshAutoFillGrant()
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

// MARK: - Fill without verification

/// Security goal: none is added here; the user gives up the AutoFill prompt on purpose, per kind
/// (`SilentAutoFill`). While VaultPass is unlocked and at least one kind is allowed, the 64-byte
/// vault key is kept for the AutoFill and Safari extensions as a `SilentAutoFillGrant`, so they can
/// open the cached vault without the master password, Touch ID or Face ID.
///
/// What still protects the key: the same entry policy as "Never lock" (`WhenUnlockedThisDeviceOnly`,
/// never in iCloud Keychain, only this team's access group), and the grant lives only as long as
/// this unlocked session: every lock, sign-out and launch deletes it, and it carries the
/// revocation generation of the session, which every lock replaces, so a grant whose delete failed
/// is refused by the extensions anyway (`OfflineCredentialVault.unlockWithoutVerification`).
///
/// Intentional limits: no grant is written while locked, so a locked VaultPass always asks; items
/// that ask for the master password again (reprompt) are never filled without a prompt; passkeys
/// signed without a prompt never report user verification (WebAuthn §6.1, UV = 0).
extension AuthRepositoryImpl {
    /// How long a grant lasts without renewal: a crash, kill or quit without a lock ends silent
    /// AutoFill within this time. Renewed at a third of it while the app runs unlocked, so a
    /// renewal delayed by App Nap or a short sleep still lands in time.
    static let autoFillGrantLifetime: TimeInterval = 10 * 60
    /// The longest a grant lasts while the app is suspended and cannot renew it (iOS).
    static let autoFillGrantSuspendedLimit: TimeInterval = 12 * 60 * 60

    /// Writes the grant for the current choice while unlocked, or deletes it.
    /// - Parameter expires: nil while the app runs (rolling `autoFillGrantLifetime`, renewed);
    ///   a date when it is about to be suspended and cannot renew (iOS: when its lock timeout ends;
    ///   `.distantFuture` when it never locks on time).
    func refreshAutoFillGrant(expires: Date? = nil) async {
        autoFillGrantRevision &+= 1
        autoFillGrantRenewal?.cancel()
        autoFillGrantRenewal = nil
        let revision = autoFillGrantRevision
        let generation = unlockGeneration
        guard let userId = activeUserID else { return }
        let kinds = SilentAutoFill.kinds(in: AppDefaults.store)
        guard !kinds.isEmpty, await crypto.isUnlocked, let offlineCache else {
            // Only if no newer refresh or removal decided meanwhile.
            if revision == autoFillGrantRevision { removeAutoFillGrants() }
            return
        }
        do {
            let revocation = try await offlineCache.revocationGeneration()
            var key = try await crypto.currentKeys().toData()
            defer { key.wipe() }
            // A lock or account switch during the awaits must not leave a grant behind, and a newer
            // refresh (settings change, iOS background or foreground) decides instead of this one.
            guard generation == unlockGeneration, revision == autoFillGrantRevision, activeUserID == userId else { return }
            // Suspended (iOS) the app cannot renew: its lock timeout decides, but never beyond
            // `autoFillGrantSuspendedLimit`, also when it never locks on time.
            let lifetime = expires.map { min($0.timeIntervalSinceNow, Self.autoFillGrantSuspendedLimit) }
                ?? Self.autoFillGrantLifetime
            guard lifetime > 0 else {
                removeAutoFillGrants()
                return
            }
            var data = try SilentAutoFillGrant(kinds: kinds, generation: revocation, key: key, lifetime: lifetime).encoded()
            defer { data.wipe() }
            autoFillGrantAccount = userId
            try keychain.write(data: data, key: KeychainKey.user(userId, SilentAutoFillGrant.entry))
            if expires == nil { scheduleAutoFillGrantRenewal(revision: revision) }
        } catch {
            logger.error("AutoFill grant could not be written: \(String(describing: type(of: error)), privacy: .public)")
            if revision == autoFillGrantRevision { removeAutoFillGrants() }
        }
    }

    /// Renews only the grant this refresh wrote: any newer refresh or removal stops it.
    private func scheduleAutoFillGrantRenewal(revision: UInt64) {
        autoFillGrantRenewal = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(Self.autoFillGrantLifetime / 3)) } catch { return }
            guard let self, revision == self.autoFillGrantRevision else { return }
            await self.refreshAutoFillGrant()
        }
    }

    /// Deletes the grants: the loaded account's at lock, sign-out and account switch (only it is
    /// ever granted, and those paths must not read the Keychain); every account's at launch, quit
    /// and when another account signs in beside it (`allAccounts`).
    func removeAutoFillGrants(allAccounts: Bool = true) {
        autoFillGrantRevision &+= 1
        autoFillGrantRenewal?.cancel()
        autoFillGrantRenewal = nil
        let others = allAccounts ? accountRegistry.accountIDs() : []
        let granted = [autoFillGrantAccount, loadedUserId].compactMap { $0 }
        autoFillGrantAccount = nil
        for userId in Set(others + granted) {
            do { try keychain.delete(key: KeychainKey.user(userId, SilentAutoFillGrant.entry)) }
            catch KeychainError.itemNotFound { /* Already gone: the wanted end state. */ }
            // The next lock's new revocation generation still voids it (`SilentAutoFillGrant`).
            catch { logger.error("AutoFill grant could not be deleted: \(String(describing: type(of: error)), privacy: .public)") }
        }
    }

    /// At launch the app is locked: delete any grant left by a crash or kill, and write a new
    /// revocation generation, so a grant whose delete failed is refused by the extensions too.
    func revokeAutoFillAtLaunch() async {
        removeAutoFillGrants()
        do { try await offlineCache?.revokeCredentials() }
        catch { logger.error("AutoFill revocation at launch failed: \(String(describing: type(of: error)), privacy: .public)") }
        // Already unlocked meanwhile ("Never lock" opens at launch): a grant for the new generation.
        if await crypto.isUnlocked { await refreshAutoFillGrant() }
    }
}
