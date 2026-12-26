import CryptoKit
import Foundation
import LocalAuthentication
import os.log

// Master password re-prompt, offline unlock, token refresh, and Touch ID unlock (system and embedded prompts).
// Split out of AuthRepositoryImpl.swift; stored state and shared helpers stay there.
extension AuthRepositoryImpl {
    // MARK: - Master password re-prompt

    /// Confirms that `password` is the master password of the unlocked session.
    ///
    /// - Security goal: someone at an unlocked Mac cannot reveal a re-prompt item without
    ///   the master password; guesses are throttled (2 s per consecutive failure, at most 30 s).
    /// - Algorithm: the same derivation as unlock — KDF (PBKDF2-SHA256 or Argon2id per
    ///   RFC 9106), HKDF stretch, then AES-256-CBC + HMAC-SHA256 unwrap of the stored user key
    ///   (Bitwarden Security Whitepaper §4). The unwrapped key is compared with the loaded
    ///   vault key in constant time. A wrong password fails the HMAC check of the unwrap.
    /// - Intentionally NOT done: no password hash or verifier is stored, and the session is
    ///   never unlocked or locked by this call. Failures that say nothing about the password
    ///   (vault locked, Keychain unreadable, legacy unauthenticated type-0 key) are reported
    ///   as `verificationUnavailable` and do not count towards throttling.
    func verifyMasterPassword(_ password: Data) async throws {
        guard !verificationInProgress, Date() >= nextVerification else { throw AuthError.verificationRateLimited }
        verificationInProgress = true
        defer { verificationInProgress = false }
        let generation = unlockGeneration
        var bytes = password
        defer { bytes.wipe() }

        // Session data and the loaded key; none of these failures judges the password.
        let email: String
        let kdf: KdfParams
        let encrypted: String
        var current: CryptoKeys
        do {
            let userID = try readString(key: KeychainKey.activeUserId)
            email = try account(for: userID).email
            let kdfJSON = try readString(key: KeychainKey.user(userID, "kdfParams"))
            kdf = try JSONDecoder().decode(KdfParams.self, from: Data(kdfJSON.utf8))
            encrypted = try readString(key: KeychainKey.user(userID, "encUserKey"))
            current = try await crypto.currentKeys()
        } catch {
            logger.error("Master password check unavailable: \(error.localizedDescription, privacy: .public)")
            throw AuthError.verificationUnavailable
        }
        defer {
            current.encryptionKey.wipe()
            current.macKey.wipe()
        }
        // Type-0 keys carry no MAC, so a wrong password cannot be told from a right one.
        guard encrypted.hasPrefix("2.") else { throw AuthError.verificationUnavailable }

        var master: Data
        var stretched: CryptoKeys
        do {
            master = try await crypto.makeMasterKey(password: bytes, email: email.lowercased(), kdf: kdf)
            stretched = try await crypto.stretchKey(masterKey: master)
        } catch {
            logger.error("Master password check could not derive a key: \(error.localizedDescription, privacy: .public)")
            throw AuthError.verificationUnavailable
        }
        defer {
            master.wipe()
            stretched.encryptionKey.wipe()
            stretched.macKey.wipe()
        }

        var matches = false
        do {
            var derived = try await crypto.decryptSymmetricKey(encUserKey: encrypted, stretchedKeys: stretched)
            defer {
                derived.encryptionKey.wipe()
                derived.macKey.wipe()
            }
            // Fixed key lengths; visit every byte regardless of the first mismatch.
            if derived.encryptionKey.count == current.encryptionKey.count,
               derived.macKey.count == current.macKey.count {
                var difference: UInt8 = 0
                for (a, b) in zip(derived.encryptionKey, current.encryptionKey) { difference |= a ^ b }
                for (a, b) in zip(derived.macKey, current.macKey) { difference |= a ^ b }
                matches = difference == 0
            }
        } catch {
            // The HMAC check of the unwrap failed: wrong password.
            matches = false
        }
        // Locked or re-unlocked meanwhile: the comparison no longer describes this session.
        guard generation == unlockGeneration, !Task.isCancelled else { throw AuthError.verificationUnavailable }
        guard matches else {
            verificationFailures += 1
            nextVerification = Date().addingTimeInterval(min(30, Double(verificationFailures * 2)))
            throw AuthError.invalidCredentials
        }
        verificationFailures = 0
        nextVerification = .distantPast
    }

    // MARK: - Unlock

    /// Unlocks offline: verifies the password by AES-256-CBC/HMAC-SHA256 user-key unwrap
    /// (Bitwarden Whitepaper §4). Unauthenticated legacy type-0 keys cannot verify passwords.
    /// No password verifier/hash is persisted or compared during offline unlock.
    func unlockWithPassword(_ masterPassword: Data) async throws -> Account {
        let generation = unlockGeneration
        logger.info("Unlock attempt")
        let userId: String
        do {
            userId = try readString(key: KeychainKey.activeUserId)
        } catch {
            logger.error("No active user ID in Keychain: \(error.localizedDescription, privacy: .public)")
            throw AuthError.invalidCredentials
        }

        // Read account data (email, name, serverEnvironment) once via account(for:).
        // Previously email was also read directly below for use in makeMasterKey, producing
        // a duplicate read. Now account(for:) is called first and email is reused from it.
        let restoredAccount: Account
        do {
            restoredAccount = try account(for: userId)
        } catch {
            logger.error("Missing session data in Keychain: \(error.localizedDescription, privacy: .public)")
            throw AuthError.invalidCredentials
        }

        let kdfKey    = KeychainKey.user(userId, "kdfParams")
        let encKeyKey = KeychainKey.user(userId, "encUserKey")

        let kdfJSON: String
        let encUserKey: String
        do {
            kdfJSON    = try readString(key: kdfKey)
            encUserKey = try readString(key: encKeyKey)
        } catch {
            logger.error("Missing session data in Keychain: \(error.localizedDescription, privacy: .public)")
            throw AuthError.invalidCredentials
        }

        guard let kdfData = kdfJSON.data(using: .utf8) else {
            logger.error("KDF params not valid UTF-8")
            throw AuthError.invalidCredentials
        }
        let kdfParams: KdfParams
        do {
            kdfParams = try JSONDecoder().decode(KdfParams.self, from: kdfData)
        } catch {
            logger.error("KDF params decode failed: \(error.localizedDescription, privacy: .public)")
            throw AuthError.invalidCredentials
        }

        if DebugConfig.isEnabled {
            logger.debug("[debug] unlock: KDF type=\(String(describing: kdfParams.type), privacy: .public) iterations=\(kdfParams.iterations, privacy: .public) encUserKey prefix=\(String(encUserKey.prefix(2)), privacy: .public)")
        }
        // `masterPassword` is already `Data`; pass directly to KDF (Constitution §III).
        guard encUserKey.hasPrefix("2.") else { throw AuthError.invalidCredentials }
        var masterKey  = try await crypto.makeMasterKey(
            password: masterPassword,
            email:    restoredAccount.email.lowercased(),
            kdf:      kdfParams
        )
        defer { masterKey.wipe() }
        var stretched = try await crypto.stretchKey(masterKey: masterKey)
        defer {
            stretched.encryptionKey.wipe()
            stretched.macKey.wipe()
        }
        var vaultKeys: CryptoKeys
        do {
            vaultKeys = try await crypto.decryptSymmetricKey(encUserKey: encUserKey, stretchedKeys: stretched)
        } catch {
            throw AuthError.invalidCredentials
        }
        defer {
            vaultKeys.encryptionKey.wipe()
            vaultKeys.macKey.wipe()
        }
        guard generation == unlockGeneration, !Task.isCancelled else { throw SyncError.sessionChanged }
        await crypto.unlockWith(keys: vaultKeys)
        guard generation == unlockGeneration, !Task.isCancelled else {
            await crypto.lockVault()
            throw SyncError.sessionChanged
        }

        // Restore API client state so the post-unlock sync can make authenticated requests.
        // Both baseURL and accessToken are nil on a fresh app launch until restored here.
        try await restoreAPIClient(for: restoredAccount, userId: userId, generation: generation)

        // A password unlock starts a new "Require master password" interval.
        recordPasswordUnlock(for: userId)
        logger.info("Unlock succeeded")
        // "Fill without verification": from here AutoFill may answer without a prompt.
        await refreshAutoFillGrant()
        await MainActor.run {
            NotificationCenter.default.post(name: .vaultDidUnlock, object: nil)
        }
        return restoredAccount
    }

    /// The refresh behind every authenticated request (see `VaultPassAPIClientImpl`). Runs only for
    /// the unlocked session that sent the rejected request.
    func refreshUnlockedSessionToken(rejected: String) async throws {
        let lockGeneration = unlockGeneration
        guard await crypto.isUnlocked, lockGeneration == unlockGeneration else { throw SyncError.sessionChanged }
        try await refreshSessionToken(replacing: rejected)
        guard lockGeneration == unlockGeneration else { throw SyncError.sessionChanged }
    }

    /// One refresh shared by concurrent callers; only invalid_grant revokes a session.
    ///
    /// The refresh runs to completion even when every caller stops waiting (lock, cancelled
    /// sync): a server that rotates refresh tokens invalidates the old one as soon as it
    /// answers, so abandoning the response would make the next refresh fail with
    /// invalid_grant and sign the user out. A caller that is cancelled stops waiting at once,
    /// so a hung request cannot hold the lock screen. Only sign-out cancels the request.
    ///
    /// - Parameter rejected: The token the server refused. When the Keychain already holds a
    ///   newer one, another caller finished the refresh and no request is sent.
    func refreshSessionToken(replacing rejected: String? = nil) async throws {
        let generation = await crypto.sessionGeneration
        // No suspension from here until the task is stored: a second refresh must neither start
        // in parallel nor use a refresh token that the first one already rotated.
        // A refresh still running for an account that is no longer active (an account switch
        // does not cancel it) finishes first; one for the active account is shared.
        while let running = tokenRefreshTask {
            if tokenRefreshAccount == (try? readString(key: KeychainKey.activeUserId)) {
                return try await Self.awaitShared(running)
            }
            _ = try? await Self.awaitShared(running)
            try Task.checkCancellation()
        }
        guard let userId = try? readString(key: KeychainKey.activeUserId),
              let refreshToken = unsavedRefreshTokens[userId]
                ?? (try? readString(key: KeychainKey.user(userId, "refreshToken"))) else {
            throw SyncError.networkUnavailable
        }
        if unsavedRefreshTokens[userId] == nil, let rejected, let current = try? readString(key: KeychainKey.user(userId, "accessToken")), current != rejected {
            return await restoreAPIAccessToken()
        }
        let lockGeneration = unlockGeneration
        let id = UUID()
        let task = Task { [self] in
            defer {
                if tokenRefreshID == id { tokenRefreshTask = nil; tokenRefreshID = nil; tokenRefreshAccount = nil }
            }
            do {
                // An account switch before this task started may have pointed the API client at
                // another server, which must never receive this account's refresh token.
                guard lockGeneration == unlockGeneration else { throw SyncError.sessionChanged }
                let tokens = try await apiClient.refreshAccessToken(refreshToken: refreshToken)
                // The server may already have rotated the refresh token: keep it for this
                // account even after a switch, or returning to it would need a new sign-in.
                // A signed-out account is gone from the list; its tokens are dropped.
                guard accountRegistry.accountIDs().contains(userId) else {
                    await restoreAPIAccessToken()
                    throw SyncError.sessionChanged
                }
                // Persist the rotated refresh token first, even after a lock: the session
                // (and its Keychain tokens) survives lock/unlock.
                let rotated = tokens.refreshToken ?? refreshToken
                unsavedRefreshTokens[userId] = rotated
                do {
                    try writeString(rotated, key: KeychainKey.user(userId, "refreshToken"))
                    try writeString(tokens.accessToken, key: KeychainKey.user(userId, "accessToken"))
                    unsavedRefreshTokens[userId] = nil
                } catch {
                    // The API client already uses the new access token, so the request goes on.
                    // The next refresh uses the token kept in memory and stores its successor.
                    logger.error("Rotated session tokens could not be stored; kept in memory")
                }
                guard (try? readString(key: KeychainKey.activeUserId)) == userId else {
                    // Switched account meanwhile: the API client received this account's new
                    // token; put back the active session's token (none while it is locked).
                    await restoreAPIAccessToken()
                    throw SyncError.sessionChanged
                }
                // The vault locked while the request was in flight. Still locked: hold no token.
                // Unlocked again: replace the old token that the unlock restored.
                if lockGeneration != unlockGeneration { await restoreAPIAccessToken() }
            } catch APIError.httpError(let status, let body) {
                guard await crypto.sessionGeneration == generation else { throw SyncError.sessionChanged }
                if (status == 400 || status == 401),
                   let data = body.data(using: .utf8),
                   let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   object["error"] as? String == "invalid_grant" {
                    throw SyncError.unauthorized
                }
                throw SyncError.networkUnavailable
            }
        }
        tokenRefreshTask = task
        tokenRefreshID = id
        tokenRefreshAccount = userId
        try await Self.awaitShared(task)
    }

    /// Sets the API client's bearer token to the one of the current unlocked session,
    /// or clears it when no session is unlocked.
    /// Points the API client at the unlocked account. A lock or account switch can finish during
    /// these calls; this older unlock must then leave no token or server behind and must not
    /// report success, or a locked app would keep a usable bearer token.
    // Internal: `unlockAutomatically()` in AuthRepositoryImpl+NeverLock uses it too.
    func restoreAPIClient(for account: Account, userId: String, generation: UInt64) async throws {
        serverEnvironment = account.serverEnvironment
        await apiClient.setServerEnvironment(account.serverEnvironment)
        if generation == unlockGeneration {
            if let accessToken = try? readString(key: KeychainKey.user(userId, "accessToken")) {
                await apiClient.setAccessToken(accessToken)
            } else {
                logger.error("Unlock: access token not found in Keychain — sync will fail with 401")
            }
        }
        guard generation == unlockGeneration else {
            // Put back what the newer state wants: its own server and token, or none when locked.
            if let current = serverEnvironment { await apiClient.setServerEnvironment(current) }
            await restoreAPIAccessToken()
            throw SyncError.sessionChanged
        }
    }

    private func restoreAPIAccessToken() async {
        if await crypto.isUnlocked,
           let userId = try? readString(key: KeychainKey.activeUserId),
           let token = try? readString(key: KeychainKey.user(userId, "accessToken")) {
            let lockGeneration = unlockGeneration
            await apiClient.setAccessToken(token)
            // A lock during the call above may have cleared the token before it was set.
            if lockGeneration != unlockGeneration, !(await crypto.isUnlocked) { await apiClient.clearAccessToken() }
        } else {
            await apiClient.clearAccessToken()
        }
    }

    /// Waits for `task` without cancelling it; a cancelled caller stops waiting immediately
    /// and receives `CancellationError`. `Task.value` alone would keep waiting.
    nonisolated private static func awaitShared(_ task: Task<Void, Error>) async throws {
        let gate = ResumeOnce()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                gate.install(continuation)
                Task { gate.resolve(await task.result) }
            }
        } onCancel: {
            gate.resolve(.failure(CancellationError()))
        }
    }

    // MARK: - Biometric unlock

    var deviceBiometricCapable: Bool {
        var error: NSError?
        let capable = LAContext().canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &error)
        logBiometricAvailabilityFailure(error)
        return capable
    }

    var biometricUnlockAvailable: Bool {
        // Fast synchronous check for UI binding (design Decision 5).
        // Actual Keychain item existence is verified only inside unlockWithBiometrics().
        guard AppDefaults.store.bool(forKey: "biometricUnlockEnabled"), activeBiometricEnrolled != false else { return false }
        // The interval ran out: the unlock screen hides Touch ID and asks for the password.
        guard !biometricPausedForPassword else { return false }
        var error: NSError?
        let available = LAContext().canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &error)
        logBiometricAvailabilityFailure(error)
        return available
    }

    /// Logs the `NSError` discarded by `canEvaluatePolicy` so the reason biometrics are
    /// considered unavailable is diagnosable (#67), instead of collapsing it to a bare
    /// `Bool`. Skips the routine device states (no hardware, no enrollment, no passcode
    /// set) — those are normal, not failures, and would otherwise log on every render.
    private func logBiometricAvailabilityFailure(_ error: NSError?) {
        guard let error else { return }
        if let laError = error as? LAError {
            switch laError.code {
            case .biometryNotAvailable, .biometryNotEnrolled, .passcodeNotSet:
                return
            default:
                break
            }
        }
        logger.error("Biometric availability check failed: \(error.localizedDescription, privacy: .public)")
    }

    func enableBiometricUnlock() async throws {
        // Guard: vault must be unlocked — keys must be in memory (spec requirement).
        guard await crypto.isUnlocked else {
            throw AuthError.biometricUnavailable
        }
        let generation = unlockGeneration
        guard let userId = try? readString(key: KeychainKey.activeUserId) else {
            throw AuthError.biometricUnavailable
        }
        var keys = try await crypto.currentKeys()
        var data = keys.toData()
        defer {
            data.wipe()
            keys.encryptionKey.wipe()
            keys.macKey.wipe()
        }
        // A lock or account switch during the call above: these keys must not be stored under the
        // account that is active now, nor after the vault locked.
        guard generation == unlockGeneration, (try? readString(key: KeychainKey.activeUserId)) == userId else {
            throw SyncError.sessionChanged
        }
        try biometricKeychain.writeBiometric(
            data: data,
            key: KeychainKey.biometricVaultKey(userId)
        )
        try writeString("1", key: KeychainKey.user(userId, "biometricUnlock"))
        activeBiometricEnrolled = true
        AppDefaults.store.set(true, forKey: "biometricUnlockEnabled")
        logger.info("Biometric unlock enabled")
    }

    func disableBiometricUnlock() async throws {
        let userId = try readString(key: KeychainKey.activeUserId)
        try biometricKeychain.deleteBiometric(key: KeychainKey.biometricVaultKey(userId))
        activeBiometricEnrolled = false
        if accountRegistry.accountIDs().count > 1 {
            try writeString("0", key: KeychainKey.user(userId, "biometricUnlock"))
        }
        // The app-wide preference stays on while another account still uses Touch ID.
        let othersEnrolled = accountRegistry.accountIDs().contains { $0 != userId && biometricEnrollment(for: $0) == true }
        if !othersEnrolled { AppDefaults.store.set(false, forKey: "biometricUnlockEnabled") }
        logger.info("Biometric unlock disabled")
    }

    func unlockWithBiometrics() async throws -> Account {
        let generation = unlockGeneration
        logger.info("Biometric unlock attempt")
        guard !biometricPausedForPassword else {
            logger.info("Biometric unlock refused: the master password is required first")
            throw AuthError.biometricUnavailable
        }
        guard let userId = try? readString(key: KeychainKey.activeUserId) else {
            throw AuthError.biometricUnavailable
        }

        let restoredAccount: Account
        do {
            restoredAccount = try account(for: userId)
        } catch {
            logger.error("Missing session data for biometric unlock: \(error.localizedDescription, privacy: .public)")
            throw AuthError.biometricUnavailable
        }

        // Read the biometric Keychain item — evaluatePolicy runs inside readBiometric,
        // producing the inline Touch ID prompt (no security-agent modal).
        var keyData: Data
        do {
            keyData = try await biometricKeychain.readBiometric(
                key: KeychainKey.biometricVaultKey(userId)
            )
        } catch let error as KeychainError where error == .itemNotFound {
            // Keychain item deleted externally (Keychain Access, reinstall, etc.) —
            // NOT a fingerprint-change. Degrade silently: clear the flag and reset
            // the enrollment gate so re-enrollment is offered after next password unlock.
            // UnlockViewModel must NOT show an error for this case (spec §degradation).
            AppDefaults.store.set(false, forKey: "biometricUnlockEnabled")
            AppDefaults.store.set(false, forKey: "biometricEnrollmentPromptShown")
            throw AuthError.biometricItemNotFound
        } catch let laError as LAError {
            switch laError.code {
            case .userCancel, .systemCancel, .appCancel:
                // User cancelled — rethrow as errSecUserCanceled so UnlockViewModel re-arms.
                throw NSError(domain: NSOSStatusErrorDomain, code: Int(errSecUserCanceled))
            default:
                // Lockout or other LAError — surface error without clearing stored key.
                throw laError
            }
        } catch {
            // Legacy OSStatus errors from SecItemCopyMatching (e.g. .biometryCurrentSet
            // invalidation that surfaces as errSecAuthFailed on some OS versions).
            let nsError = error as NSError
            if nsError.domain == NSOSStatusErrorDomain {
                let status = OSStatus(nsError.code)
                if status == errSecUserCanceled || status == errSecAuthFailed {
                    throw error
                }
            }
            AppDefaults.store.set(false, forKey: "biometricUnlockEnabled")
            AppDefaults.store.set(false, forKey: "biometricEnrollmentPromptShown")
            throw AuthError.biometricInvalidated
        }

        // Deserialize CryptoKeys from the 64-byte blob (design Decision 1).
        defer { keyData.wipe() }
        guard var vaultKeys = CryptoKeys(data: keyData) else {
            logger.error("Biometric Keychain item has invalid format")
            throw AuthError.biometricUnavailable
        }

        defer {
            vaultKeys.encryptionKey.wipe()
            vaultKeys.macKey.wipe()
        }
        guard generation == unlockGeneration, !Task.isCancelled else { throw SyncError.sessionChanged }
        await crypto.unlockWith(keys: vaultKeys)
        guard generation == unlockGeneration, !Task.isCancelled else {
            await crypto.lockVault()
            throw SyncError.sessionChanged
        }

        // Restore API client state — same as unlockWithPassword().
        try await restoreAPIClient(for: restoredAccount, userId: userId, generation: generation)

        logger.info("Biometric unlock succeeded")
        // "Fill without verification": from here AutoFill may answer without a prompt.
        await refreshAutoFillGrant()
        await MainActor.run {
            NotificationCenter.default.post(name: .vaultDidUnlock, object: nil)
        }
        return restoredAccount
    }

    // MARK: - EmbeddedBiometricUnlock

    /// Evaluates biometric policy on `context` then reads the vault key and unlocks.
    /// If `LAAuthenticationView` was paired with `context` before this call (via
    /// `EmbeddedTouchIDView`), `evaluatePolicy` routes inline — no modal appears.
    func unlockWithBiometrics(context: LAContext) async throws -> Account {
        let generation = unlockGeneration
        logger.info("Embedded biometric unlock attempt")
        guard !biometricPausedForPassword else {
            logger.info("Biometric unlock refused: the master password is required first")
            throw AuthError.biometricUnavailable
        }
        guard let userId = try? readString(key: KeychainKey.activeUserId) else {
            throw AuthError.biometricUnavailable
        }

        let restoredAccount: Account
        do {
            restoredAccount = try account(for: userId)
        } catch {
            logger.error("Missing session data for embedded biometric unlock: \(error.localizedDescription, privacy: .public)")
            throw AuthError.biometricUnavailable
        }

        // readBiometric(key:context:) calls evaluatePolicy on the provided context.
        // Because LAAuthenticationView is paired with it, no modal appears.
        var keyData: Data
        do {
            keyData = try await biometricKeychain.readBiometric(
                key: KeychainKey.biometricVaultKey(userId),
                context: context
            )
        } catch let error as KeychainError where error == .itemNotFound {
            // Same silent-degradation path as the non-embedded overload above.
            AppDefaults.store.set(false, forKey: "biometricUnlockEnabled")
            AppDefaults.store.set(false, forKey: "biometricEnrollmentPromptShown")
            throw AuthError.biometricItemNotFound
        } catch {
            // Let LAError (cancel, lockout) propagate — caller handles re-arming.
            throw error
        }

        defer { keyData.wipe() }
        guard var vaultKeys = CryptoKeys(data: keyData) else {
            logger.error("Embedded biometric Keychain item has invalid format")
            throw AuthError.biometricUnavailable
        }

        defer {
            vaultKeys.encryptionKey.wipe()
            vaultKeys.macKey.wipe()
        }
        guard generation == unlockGeneration, !Task.isCancelled else { throw SyncError.sessionChanged }
        await crypto.unlockWith(keys: vaultKeys)
        guard generation == unlockGeneration, !Task.isCancelled else {
            await crypto.lockVault()
            throw SyncError.sessionChanged
        }
        try await restoreAPIClient(for: restoredAccount, userId: userId, generation: generation)

        logger.info("Embedded biometric unlock succeeded")
        // "Fill without verification": from here AutoFill may answer without a prompt.
        await refreshAutoFillGrant()
        await MainActor.run {
            NotificationCenter.default.post(name: .vaultDidUnlock, object: nil)
        }
        return restoredAccount
    }
}
