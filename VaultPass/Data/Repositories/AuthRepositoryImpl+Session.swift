import CryptoKit
import Foundation
import LocalAuthentication
import os.log

// Session: stored account, sign-out and lock.
// Split out of AuthRepositoryImpl.swift; stored state and shared helpers stay there.
extension AuthRepositoryImpl {
    // MARK: - Session

    func storedAccount() -> Account? {
        guard let userId = try? readString(key: KeychainKey.activeUserId) else {
            logger.debug("No stored account — activeUserId not found")
            return nil
        }
        activeBiometricEnrolled = biometricEnrollment(for: userId)
        activePasswordUnlockAt = passwordUnlockDate(for: userId)
        // Also adopts an account signed in before several accounts were supported.
        loadedAccountIDs = accountRegistry.accountIDs()
        do {
            return try account(for: userId)
        } catch {
            logger.error("Failed to reconstruct account for stored userId: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    /// Signs out the active account. Other signed-in accounts stay: the next one becomes
    /// active (locked), and only the signed-out account's tokens and keys are removed.
    func signOut() async throws {
        unlockGeneration &+= 1
        removeAutoFillGrants(allAccounts: false)
        await crypto.lockVault()
        await onVaultLocked?()
        // Only this account's refresh is cancelled; another account's may still be saving
        // that account's rotated token.
        // An unreadable keychain throws `AccountError.storageUnavailable` here, before anything
        // is removed: a guess at the signing-out account could wipe every other account.
        let activeID = try loadedUserId ?? accountRegistry.activeID()
        let refreshing = tokenRefreshAccount
        if refreshing == nil || refreshing == activeID {
            tokenRefreshTask?.cancel()
            _ = await tokenRefreshTask?.result
        }
        logger.info("Signing out — clearing session data")
        if let id = activeID { unsavedRefreshTokens[id] = nil }
        isAddingAccount = false
        addingFromAccountID = nil
        // Prefer the loaded identity: sign-out should not need a credential read. Launch
        // loads the account outside this repository, so fall back to the account list then;
        // guessing "last account" would delete every other account's sign-in.
        let signingOut = activeID
        let remaining = signingOut.map { id in (loadedAccountIDs ?? accountRegistry.accountIDs()).filter { $0 != id } } ?? []
        var deletionError: Error?
        do {
            if remaining.isEmpty {
                LoginUsage.clear()
                SyncTimestampRepositoryImpl.clearAll()
            } else if let signingOut {
                // The email only names a timestamp an earlier version wrote; an unreadable
                // email leaves at most that display-only date behind.
                SyncTimestampRepositoryImpl.clear(accountID: signingOut,
                                                  email: try? readString(key: KeychainKey.user(signingOut, "email")))
            }
            // Snapshots are per account: the others stay usable offline. The last account
            // removes everything, including the shared integrity key.
            if remaining.isEmpty { try await offlineCache?.wipe() }
            else if let signingOut { try await offlineCache?.wipe(accountID: signingOut) }
        } catch {
            // Continue credential removal even when offline storage cannot be wiped.
            deletionError = error
        }
        do {
            // Each account has its own history; the others keep theirs.
            if remaining.isEmpty { try await itemHistory?.clearAll() }
            else if let signingOut { try await itemHistory?.clear(accountID: signingOut) }
        } catch {
            deletionError = deletionError ?? error
        }
        if let userId = signingOut {
            do {
                try biometricKeychain.deleteBiometric(key: KeychainKey.biometricVaultKey(userId))
                if !remaining.contains(where: { biometricEnrollment(for: $0) == true }) {
                    AppDefaults.store.set(false, forKey: "biometricUnlockEnabled")
                }
            } catch { deletionError = deletionError ?? error }
        }

        if let userId = signingOut, let next = remaining.first {
            // Point at the next account first: an interrupted sign-out never leaves the
            // signed-out account active. Deleting `activeUserId` would remove every account.
            do { try writeString(next, key: KeychainKey.activeUserId) }
            catch { deletionError = error }
            deletionError = removeAccountEntries(userId) ?? deletionError
        } else {
            // Last account: delete the consolidated session before any reads or per-key
            // mutations. A failure must reach the caller rather than reporting a completed sign-out.
            do { try keychain.delete(key: KeychainKey.activeUserId) }
            catch { deletionError = error }
            // The list went with the consolidated item; rewriting it would recreate that item.
            if let userId = signingOut {
                deletionError = removeAccountEntries(userId, updatingList: false) ?? deletionError
            }
            loadedUserId = nil
        }

        // Use self.lockVault() rather than crypto.lockVault() directly so that the
        // .vaultDidLock notification is posted — ItemEditViewModel observes it to
        // dismiss any open edit sheet and clear the plaintext DraftVaultItem (§III).
        await lockVault()

        // Clear the bearer token from the API client's memory so it cannot be read
        // from a heap dump after sign-out (Constitution §III).
        await apiClient.clearAccessToken()

        loadedAccountIDs = remaining.isEmpty ? nil : remaining
        if let next = remaining.first, let account = try? account(for: next) {
            serverEnvironment = account.serverEnvironment
            await apiClient.setServerEnvironment(account.serverEnvironment)
            activeBiometricEnrolled = biometricEnrollment(for: next)
            activePasswordUnlockAt = passwordUnlockDate(for: next)
        } else {
            serverEnvironment = nil
            activeBiometricEnrolled = nil
            activePasswordUnlockAt = nil
        }
        await onAccountChanged?()
        pendingTwoFactor  = nil
        if let deletionError { throw deletionError }
    }

    /// Per-account entries removed at sign-out. The accepted-KDF and organization-key pins
    /// stay on purpose: they protect the next sign-in to the same account.
    private static let accountEntrySuffixes = ["accessToken", "refreshToken", "encUserKey", "kdfParams",
                                               "email", "name", "serverEnvironment", "biometricUnlock", "avatarColor",
                                               AuthRepositoryImpl.passwordUnlockEntry,
                                               AuthRepositoryImpl.neverLockEntry, AuthRepositoryImpl.neverLockKeyEntry,
                                               SilentAutoFillGrant.entry]

    /// Deletes one account's entries and its place in the account list; returns the first failure.
    private func removeAccountEntries(_ userId: String, updatingList: Bool = true) -> Error? {
        var failure: Error?
        if neverLockState?.userId == userId { neverLockState = nil }
        for suffix in Self.accountEntrySuffixes {
            do { try keychain.delete(key: KeychainKey.user(userId, suffix)) }
            catch KeychainError.itemNotFound { continue }
            catch { failure = failure ?? error }
        }
        if updatingList {
            do { try accountRegistry.remove(userId) }
            catch { failure = failure ?? error }
        }
        return failure
    }

    /// The Touch ID enrollment recorded for an account; nil when none was recorded
    /// (an account from the single-account version).
    func biometricEnrollment(for userId: String) -> Bool? {  // Internal, not private: used by the extensions in AuthRepositoryImpl+*.swift.
        guard let data = try? keychain.read(key: KeychainKey.user(userId, "biometricUnlock")) else { return nil }
        return String(decoding: data, as: UTF8.self) == "1"
    }

    // MARK: - Lock

    func lockVault() async {
        unlockGeneration &+= 1
        // First: AutoFill must not open the vault without a prompt once locking has begun. Only the
        // loaded account ever holds a grant; locking reads nothing (sign-out ends with this).
        removeAutoFillGrants(allAccounts: false)
        await crypto.lockVault()
        await onVaultLocked?()
        // A token refresh in flight is not awaited: it may hang until the request times
        // out, and it clears the bearer token itself if it finishes while locked.
        await apiClient.clearAccessToken()
        do { try await offlineCache?.revokeCredentials() }
        catch { logger.error("AutoFill revocation could not be persisted") }
        await credentialIdentities?.clear()
        // Notify any open edit sheets to dismiss immediately (no confirmation prompt).
        // Posted on the main queue because subscribers are @MainActor UI components.
        await MainActor.run {
            NotificationCenter.default.post(name: .vaultDidLock, object: nil)
        }
    }
}

// MARK: - Several accounts

extension AuthRepositoryImpl: AccountDirectory {

    func accounts() -> [AccountSummary] { accountRegistry.summaries() }

    /// Nil when the keychain cannot be read (logged by the registry); the switcher then
    /// marks no account active until the next refresh, and actions re-read and throw.
    var activeAccountID: String? {
        do { return try accountRegistry.activeID() } catch { return loadedUserId }
    }

    /// - Security goal: one decrypted vault at a time. The active vault is locked first
    ///   (keys zeroed, decrypted items, key caches and the AutoFill index cleared, bearer
    ///   token dropped); the chosen account then needs its own unlock.
    func switchAccount(to id: String) async throws {
        guard accountRegistry.accountIDs().contains(id), let target = try? account(for: id) else {
            throw AccountError.unknownAccount
        }
        if pendingTwoFactor != nil { cancelTwoFactor() }
        isAddingAccount = false
        addingFromAccountID = nil
        guard try id != accountRegistry.activeID() else { return }
        // A refresh in flight for the previous account is not cancelled: it saves that
        // account's rotated token and does not touch the new session (see refreshSessionToken).
        await lockVault()
        try writeString(id, key: KeychainKey.activeUserId)
        serverEnvironment = target.serverEnvironment
        await apiClient.setServerEnvironment(target.serverEnvironment)
        activeBiometricEnrolled = biometricEnrollment(for: id)
        activePasswordUnlockAt = passwordUnlockDate(for: id)
        loadedAccountIDs = accountRegistry.accountIDs()
        logger.info("Switched the active account")
        await onAccountChanged?()
    }

    func beginAddingAccount() async {
        if pendingTwoFactor != nil { cancelTwoFactor() }
        if !isAddingAccount {
            do {
                addingFromAccountID = try accountRegistry.activeID()
            } catch {
                // Logged by the registry. Cancel then cannot restore the previous server; the
                // previous account still unlocks from its own stored server.
                addingFromAccountID = loadedUserId
            }
        }
        isAddingAccount = true
        await lockVault()
        logger.info("Adding an account")
    }

    func cancelAddingAccount() async {
        guard isAddingAccount else { return }
        if pendingTwoFactor != nil { cancelTwoFactor() }
        isAddingAccount = false
        let previous = addingFromAccountID
        addingFromAccountID = nil
        // The sign-form may have pointed the API client at another server.
        if let previous, let account = try? account(for: previous) {
            serverEnvironment = account.serverEnvironment
            await apiClient.setServerEnvironment(account.serverEnvironment)
        }
        logger.info("Adding an account was cancelled")
    }

    /// Stores the avatar color from the synced profile for the switcher; writes only on change.
    func recordAvatarColor(_ color: String?, for accountID: String) {
        guard accountRegistry.accountIDs().contains(accountID) else { return }
        let key = KeychainKey.user(accountID, "avatarColor")
        let stored = (try? keychain.read(key: key)).map { String(decoding: $0, as: UTF8.self) }
        guard stored != color else { return }
        do {
            if let color, AccountRegistry.isHexColor(color) { try writeString(color, key: key) }
            else { try keychain.delete(key: key) }
        } catch {
            // Cosmetic only: the switcher falls back to a color derived from the account.
            logger.error("Saving the avatar color failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    func signOut(accountID: String) async throws {
        guard try accountID != accountRegistry.activeID() else {
            try await signOut()
            return
        }
        guard accountRegistry.accountIDs().contains(accountID) else { throw AccountError.unknownAccount }
        var failure: Error?
        SyncTimestampRepositoryImpl.clear(accountID: accountID,
                                          email: try? readString(key: KeychainKey.user(accountID, "email")))
        do { try await itemHistory?.clear(accountID: accountID) }
        catch { failure = error }
        // Its offline snapshot must not outlive the sign-out (it holds that account's vault).
        do { try await offlineCache?.wipe(accountID: accountID) }
        catch { failure = failure ?? error }
        do { try biometricKeychain.deleteBiometric(key: KeychainKey.biometricVaultKey(accountID)) }
        catch { failure = failure ?? error }
        failure = removeAccountEntries(accountID) ?? failure
        unsavedRefreshTokens[accountID] = nil
        loadedAccountIDs = accountRegistry.accountIDs()
        logger.info("Signed out an inactive account")
        await onAccountChanged?()
        if let failure { throw failure }
    }
}
