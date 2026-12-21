import CryptoKit
import Foundation
import LocalAuthentication
import os.log

// MARK: - AuthRepositoryImpl

/// Concrete implementation of `AuthRepository`.
///
/// Orchestrates the full Bitwarden login flow:
///   1. POST `/accounts/prelogin` → KDF params
///   2. Derive master key (PBKDF2 or Argon2id) locally
///   3. POST `/connect/token` → access + refresh tokens
///   4. Decrypt encUserKey → vault symmetric keys
///   5. Unlock `VaultPassCryptoServiceImpl` with vault keys
///   6. Persist tokens + metadata in Keychain
///
/// Two-factor flow: `loginWithPassword` returns `.requiresTwoFactor` and stores
/// pending state in-memory; `loginWithTOTP` completes the challenge.
///
/// Thread safety: all mutable state is read/written on the calling actor.
/// `@MainActor` annotation ensures single-threaded access during tests and UI.
@MainActor
final class AuthRepositoryImpl: AuthRepository, EmbeddedBiometricUnlock {

    // MARK: - Dependencies

    let apiClient:  any VaultPassAPIClientProtocol  // Internal, not private: used by the extensions in AuthRepositoryImpl+*.swift.
    let crypto:     any VaultPassCryptoService  // Internal, not private: used by the extensions in AuthRepositoryImpl+*.swift.
    let keychain:   any KeychainService  // Internal, not private: used by the extensions in AuthRepositoryImpl+*.swift.
    let biometricKeychain: any BiometricKeychainService  // Internal, not private: used by the extensions in AuthRepositoryImpl+*.swift.
    let offlineCache: EncryptedVaultCache?  // Internal, not private: used by the extensions in AuthRepositoryImpl+*.swift.
    let itemHistory: (any ItemHistoryRepository)?  // Internal, not private: used by the extensions in AuthRepositoryImpl+*.swift.
    let credentialIdentities: CredentialIdentitySync?  // Internal, not private: used by the extensions in AuthRepositoryImpl+*.swift.

    let logger = Logger(subsystem: "com.vaultpass", category: "AuthRepository")  // Internal, not private: used by the extensions in AuthRepositoryImpl+*.swift.

    // MARK: - Server configuration

    /// Purges decrypted stores and both key caches before any AutoFill I/O.
    var onVaultLocked: (@MainActor () async -> Void)?
    var onAccountChanged: (@MainActor @Sendable () -> Void)?
    /// Asks the user to accept a weaker security parameter (set by AppContainer; nil = refuse).
    var confirmSecurityChange: (@MainActor (SecurityConfirmation) async -> Bool)?
    /// Shows a non-blocking security warning (set by AppContainer).
    var showSecurityWarning: (@MainActor (String) -> Void)?
    var serverEnvironment: ServerEnvironment?  // Setter internal, not private: set by the extensions in AuthRepositoryImpl+*.swift.

    // MARK: - Pending 2FA state
    // Set by loginWithPassword when the server requests 2FA; consumed by loginWithTOTP.

    struct PendingTwoFactor {  // Internal, not private: used by the extensions in AuthRepositoryImpl+*.swift.
        let email:         String
        let passwordHash:  String
        let kdfParams:     KdfParams
        // `var` so cancelTwoFactor() can zero the key buffers before releasing the struct
        // (Constitution §III). Swift ARC does not guarantee immediate deallocation on nil.
        var stretchedKeys: CryptoKeys
        let deviceId:      String
    }
    var pendingTwoFactor: PendingTwoFactor?  // Internal, not private: used by the extensions in AuthRepositoryImpl+*.swift.
    var loadedUserId: String?  // Internal, not private: used by the extensions in AuthRepositoryImpl+*.swift.
    var unlockGeneration: UInt64 = 0  // Internal, not private: used by the extensions in AuthRepositoryImpl+*.swift.

    // MARK: - Accounts

    /// User IDs signed in on this Mac (see `AccountRegistry`).
    let accountRegistry: AccountRegistry
    /// The account to return to when "Add Account" is cancelled.
    var addingFromAccountID: String?  // Internal, not private: used by the extensions in AuthRepositoryImpl+*.swift.
    var isAddingAccount = false  // Setter internal, not private: set by the extensions in AuthRepositoryImpl+*.swift.
    /// Cached "Never lock" choice of one account; see `AuthRepositoryImpl+NeverLock`.
    var neverLockState: (userId: String, enabled: Bool)?
    /// Accounts locked by hand in this run. Keeps them locked even if deleting the kept key failed.
    var automaticUnlockPaused: Set<String> = []
    /// Bumped by every AutoFill grant refresh and removal: only the latest may write
    /// (`refreshAutoFillGrant`), so an older one finishing late cannot restore a stale grant.
    var autoFillGrantRevision: UInt64 = 0
    /// Renews the AutoFill grant before its short lifetime ends, while the app runs unlocked.
    var autoFillGrantRenewal: Task<Void, Never>?
    /// The account the last AutoFill grant was written for, so a lock deletes exactly that one
    /// without reading the Keychain.
    var autoFillGrantAccount: String?
    /// Whether the active account enrolled Touch ID; nil for an account from before
    /// several accounts were supported, where the app-wide preference decides alone.
    /// Cached so `biometricUnlockAvailable` stays a keychain-free check.
    var activeBiometricEnrolled: Bool?  // Internal, not private: used by the extensions in AuthRepositoryImpl+*.swift.
    /// The account list as last loaded (launch, sign-in, switch). Sign-out uses it instead of
    /// reading the keychain, like `loadedUserId`.
    var loadedAccountIDs: [String]?  // Internal, not private: used by the extensions in AuthRepositoryImpl+*.swift.
    /// When the active account last proved its master password (sign-in or password unlock),
    /// cached with `activeBiometricEnrolled` so `biometricUnlockAvailable` stays keychain-free.
    var activePasswordUnlockAt: Date?
    /// Settings > Security > "Require master password", in days (see
    /// `AppVisibilityPolicy.reauthIntervalOptions`); applied by AppLifetimeController.
    var masterPasswordIntervalDays = 14

    // MARK: - Init

    init(
        apiClient: any VaultPassAPIClientProtocol,
        crypto:    any VaultPassCryptoService,
        keychain:  any KeychainService,
        biometricKeychain: any BiometricKeychainService,
        offlineCache: EncryptedVaultCache? = nil,
        itemHistory: (any ItemHistoryRepository)? = nil,
        credentialIdentities: CredentialIdentitySync? = nil
    ) {
        self.apiClient = apiClient
        self.crypto    = crypto
        self.keychain  = keychain
        self.biometricKeychain = biometricKeychain
        self.offlineCache = offlineCache
        self.itemHistory = itemHistory
        self.credentialIdentities = credentialIdentities
        self.accountRegistry = AccountRegistry(keychain: keychain)
    }

    // MARK: - Server configuration

    func validateServerURL(_ urlString: String) throws {
        // Strip trailing slash for normalisation.
        let trimmed = urlString.hasSuffix("/") ? String(urlString.dropLast()) : urlString
        // Only HTTPS is permitted — Constitution §III requires all vault communication
        // to use TLS. Allowing http:// would expose the master password hash and tokens
        // to network interception even on "trusted" local networks.
        guard let url = URL(string: trimmed),
              url.scheme == "https",
              url.host != nil else {
            throw AuthError.invalidURL
        }
    }

    func setServerEnvironment(_ environment: ServerEnvironment) async throws {
        // While another account is being added, the signed-in accounts keep their local data.
        if !isAddingAccount, let stored = storedAccount(), stored.serverEnvironment != environment {
            let others = accountRegistry.accountIDs().filter { $0 != stored.userId }
            if others.isEmpty {
                LoginUsage.clear()
                SyncTimestampRepositoryImpl.clearAll()
                try await offlineCache?.wipe()
                try await itemHistory?.clearAll()
            } else {
                // Only the active account's local data belongs to the old server; the other
                // signed-in accounts keep their snapshots, history and sync times.
                SyncTimestampRepositoryImpl.clear(accountID: stored.userId, email: stored.email)
                try await offlineCache?.wipe(accountID: stored.userId)
                try await itemHistory?.clear(accountID: stored.userId)
            }
        }
        serverEnvironment = environment
        await apiClient.setServerEnvironment(environment)
    }

    // MARK: - Master password re-prompt state

    var verificationInProgress = false  // Internal, not private: used by the extensions in AuthRepositoryImpl+*.swift.
    var nextVerification = Date.distantPast  // Internal, not private: used by the extensions in AuthRepositoryImpl+*.swift.
    var verificationFailures = 0  // Internal, not private: used by the extensions in AuthRepositoryImpl+*.swift.

    // MARK: - Token refresh state

    var tokenRefreshTask: Task<Void, Error>?  // Internal, not private: used by the extensions in AuthRepositoryImpl+*.swift.
    var tokenRefreshID: UUID?  // Internal, not private: used by the extensions in AuthRepositoryImpl+*.swift.
    /// The account whose refresh `tokenRefreshTask` runs; it may no longer be active.
    var tokenRefreshAccount: String?  // Internal, not private: used by the extensions in AuthRepositoryImpl+*.swift.
    /// Rotated refresh tokens that the keychain refused to store, per account. The server has
    /// already invalidated the stored one, so using that again would sign the account out.
    var unsavedRefreshTokens: [String: String] = [:]  // Internal, not private: used by the extensions in AuthRepositoryImpl+*.swift.

    // MARK: - Private helpers

    /// Completes a successful token exchange: decrypts vault key, stores credentials, returns Account.
    func finalizeSession(  // Internal, not private: used by the extensions in AuthRepositoryImpl+*.swift.
        tokenResp:   TokenResponse,
        stretched:   CryptoKeys,
        kdfParams:   KdfParams,
        environment: ServerEnvironment
    ) async throws -> Account {
        // Vaultwarden omits UserId/Email from the token response body (unlike the official
        // Bitwarden server, which includes them as PascalCase fields). Extract identity from
        // JWT claims instead: sub → userId, email → email, name → display name.
        // Trust model: the JWT was just issued by the user's own configured server over HTTPS
        // and is only used to read their own identity — not to make authorization decisions.
        // A malicious server could falsify these claims, but trusting the chosen server is
        // an explicit prerequisite of self-hosting. Signature verification is skipped for
        // this reason — see decodeJWTClaims for the full rationale.
        let jwtClaims = decodeJWTClaims(tokenResp.accessToken)
        let reportedUserID = tokenResp.userId ?? jwtClaims["sub"] as? String
        let email  = tokenResp.email  ?? jwtClaims["email"] as? String
        let name   = tokenResp.name   ?? jwtClaims["name"] as? String

        if DebugConfig.isEnabled {
            let jwtKeys = jwtClaims.keys.sorted().joined(separator: ", ")
            logger.debug("[debug] finalizeSession: body userId=\(tokenResp.userId != nil, privacy: .public) email=\(tokenResp.email != nil, privacy: .public) | JWT claims: [\(jwtKeys, privacy: .public)] | resolved userId=\(reportedUserID != nil, privacy: .public) email=\(email != nil, privacy: .public)")
        }

        guard let reportedUserID,
              let email,
              let encKey       = tokenResp.key,
              let accessToken  = tokenResp.accessToken.isEmpty ? nil : tokenResp.accessToken,
              let refreshToken = tokenResp.refreshToken else {
            logger.error("finalizeSession: missing required fields — userId=\(reportedUserID != nil, privacy: .public) email=\(email != nil, privacy: .public) key=\(tokenResp.key != nil, privacy: .public) accessTokenNonEmpty=\(!tokenResp.accessToken.isEmpty, privacy: .public) refreshToken=\(tokenResp.refreshToken != nil, privacy: .public)")
            throw AuthError.invalidCredentials
        }
        // The local ID tells apart accounts that two servers report with the same user UUID.
        let userId = accountRegistry.localID(serverUserID: reportedUserID,
                                             origin: AccountRegistry.origin(of: environment.base))
        logger.info("Session finalized for user \(userId, privacy: .private)")
        unsavedRefreshTokens[userId] = nil

        let previousID = try? readString(key: KeychainKey.activeUserId)
        let knownAccounts = accountRegistry.accountIDs()
        if let previousID, previousID != userId {
            if knownAccounts.contains(previousID) {
                // Another account signs in beside the previous one, which stays signed in.
                // Its vault must not stay decrypted next to this one (normally already locked
                // by `beginAddingAccount`); its local data stays for when it is used again.
                // Its AutoFill grant goes with it; the new account's is written below.
                removeAutoFillGrants()
                await onVaultLocked?()
                await credentialIdentities?.clear()
            } else {
                LoginUsage.clear()
                SyncTimestampRepositoryImpl.clearAll()
                try await offlineCache?.wipe()
                try await itemHistory?.clearAll()
                try await disableBiometricUnlock()
            }
        }

        // Decrypt the encrypted user key using the stretched master keys.
        if DebugConfig.isEnabled {
            logger.debug("[debug] decrypting encUserKey (type prefix: \(String(encKey.prefix(2)), privacy: .public))")
        }
        let vaultKeys = try await crypto.decryptSymmetricKey(
            encUserKey:    encKey,
            stretchedKeys: stretched
        )
        if DebugConfig.isEnabled {
            logger.debug("[debug] vault keys decrypted — encKey=\(vaultKeys.encryptionKey.count, privacy: .public) bytes, macKey=\(vaultKeys.macKey.count, privacy: .public) bytes")
        }
        await crypto.unlockWith(keys: vaultKeys)

        // Persist session data in Keychain.
        try writeString(userId,       key: KeychainKey.activeUserId)
        try writeString(accessToken,  key: KeychainKey.user(userId, "accessToken"))
        try writeString(refreshToken, key: KeychainKey.user(userId, "refreshToken"))
        try writeString(encKey,       key: KeychainKey.user(userId, "encUserKey"))
        try writeString(email,        key: KeychainKey.user(userId, "email"))
        if let name {
            try writeString(name,     key: KeychainKey.user(userId, "name"))
        }

        // Persist KDF params for offline unlock.
        let kdfJSON = try JSONEncoder().encode(kdfParams)
        try keychain.write(data: kdfJSON, key: KeychainKey.user(userId, "kdfParams"))

        // Persist server environment for unlock.
        let envJSON = try JSONEncoder().encode(environment)
        try keychain.write(data: envJSON, key: KeychainKey.user(userId, "serverEnvironment"))

        await apiClient.setAccessToken(accessToken)

        if !knownAccounts.contains(userId) {
            do {
                // An account added beside others has not enrolled Touch ID yet.
                if !knownAccounts.isEmpty { try writeString("0", key: KeychainKey.user(userId, "biometricUnlock")) }
                try accountRegistry.add(userId)
            } catch {
                // The account works as the active one (the registry always lists it); it is
                // only missing from the switcher while another account is active.
                logger.error("Recording the new account failed: \(error.localizedDescription, privacy: .public)")
            }
        }
        activeBiometricEnrolled = biometricEnrollment(for: userId)
        // Signing in proves the master password, like a password unlock.
        recordPasswordUnlock(for: userId)
        loadedAccountIDs = accountRegistry.accountIDs()
        isAddingAccount = false
        addingFromAccountID = nil
        // After the active account is recorded: the grant belongs to it.
        // "Fill without verification": from here AutoFill may answer without a prompt.
        await refreshAutoFillGrant()

        await onAccountChanged?()
        return Account(
            userId:            userId,
            email:             email,
            name:              name,
            serverEnvironment: environment
        )
    }

    // MARK: - Master password interval

    static let passwordUnlockEntry = "passwordUnlockAt"

    /// When `accountID` last proved its master password; nil when unknown, which the policy
    /// treats as "password required" (fail closed).
    func passwordUnlockDate(for accountID: String) -> Date? {
        do {
            let raw = try readString(key: KeychainKey.user(accountID, Self.passwordUnlockEntry))
            guard let seconds = TimeInterval(raw), seconds.isFinite else {
                logger.error("Stored master password unlock time is unreadable; the password is required")
                return nil
            }
            return Date(timeIntervalSince1970: seconds)
        } catch KeychainError.itemNotFound {
            return nil
        } catch {
            logger.error("Reading the master password unlock time failed: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    /// Starts a new "Require master password" interval after a sign-in or password unlock.
    /// Kept in the keychain (not UserDefaults), so another process cannot extend Touch ID's
    /// window by editing a preference file. A failed write only shortens the window: the
    /// next launch reads no date and asks for the password.
    func recordPasswordUnlock(for accountID: String) {
        let now = Date()
        activePasswordUnlockAt = now
        do { try writeString(String(now.timeIntervalSince1970), key: KeychainKey.user(accountID, Self.passwordUnlockEntry)) }
        catch { logger.error("Saving the master password unlock time failed: \(error.localizedDescription, privacy: .public)") }
    }

    /// True when Touch ID is set up but the master password must be entered first, because
    /// the "Require master password" interval has run out (`AppVisibilityPolicy`).
    var biometricPausedForPassword: Bool {
        guard AppDefaults.store.bool(forKey: "biometricUnlockEnabled"), activeBiometricEnrolled != false else { return false }
        return AppVisibilityPolicy.requiresMasterPassword(lastPasswordUnlock: activePasswordUnlockAt,
                                                         intervalDays: masterPasswordIntervalDays, now: Date())
    }

    /// Reconstructs an `Account` from Keychain data for a known `userId`.
    func account(for userId: String) throws -> Account {  // Internal, not private: used by the extensions in AuthRepositoryImpl+*.swift.
        let email = try readString(key: KeychainKey.user(userId, "email"))
        let name  = try? readString(key: KeychainKey.user(userId, "name"))
        let envData = try keychain.read(key: KeychainKey.user(userId, "serverEnvironment"))

        let env: ServerEnvironment
        do {
            env = try JSONDecoder().decode(ServerEnvironment.self, from: envData)
        } catch {
            logger.error("Server environment decode failed: \(error.localizedDescription, privacy: .public)")
            throw AuthError.invalidCredentials
        }
        return Account(userId: userId, email: email, name: name, serverEnvironment: env)
    }

    /// Returns the persisted device identifier UUID, generating and storing one on first use.
    ///
    /// Per Bitwarden device registration requirements, each installation should present a
    /// stable UUID. Stored under `bw.macos:deviceIdentifier` (not per-user; shared across accounts).
    func deviceIdentifier() throws -> String {  // Internal, not private: used by the extensions in AuthRepositoryImpl+*.swift.
        do {
            return try readString(key: KeychainKey.deviceIdentifier)
        } catch {
            logger.debug("No device identifier — generating new UUID")
        }
        let newId = UUID().uuidString
        try writeString(newId, key: KeychainKey.deviceIdentifier)
        return newId
    }

    /// Reads a UTF-8 string from the Keychain.
    func readString(key: String) throws -> String {  // Internal, not private: used by the extensions in AuthRepositoryImpl+*.swift.
        let data = try keychain.read(key: key)
        guard let string = String(data: data, encoding: .utf8) else {
            throw AuthError.invalidCredentials
        }
        if key == KeychainKey.activeUserId { loadedUserId = string }
        return string
    }

    /// Writes a UTF-8 string to the Keychain.
    func writeString(_ value: String, key: String) throws {  // Internal, not private: used by the extensions in AuthRepositoryImpl+*.swift.
        guard let data = value.data(using: .utf8) else {
            throw AuthError.invalidCredentials
        }
        try keychain.write(data: data, key: key)
        if key == KeychainKey.activeUserId { loadedUserId = value }
    }

    /// Decodes the payload of a JWT access token without verifying the signature.
    ///
    /// Vaultwarden does not return `UserId` or `Email` in the token response body —
    /// they are present as standard JWT claims (`sub` = userId, `email` = email, `name` = name).
    ///
    /// - Security goal: extract the user's own identity fields from a freshly-issued token.
    /// - Why signature skip is safe: the token arrived over HTTPS from our configured server
    ///   moments ago and is only used to read `sub`/`email`/`name` for local Keychain storage.
    ///   It is never used for access-control or authorization decisions.
    /// - What this does NOT protect against: a compromised or malicious self-hosted server.
    ///   If the server issues a JWT with a falsified `sub`, we would store the wrong userId.
    ///   Defending against a malicious server is out of scope — the user chose to trust it.
    /// - Base64url decoding per RFC 7519 §3 (JWT compact serialization: header.payload.signature).
    ///
    /// - Parameter jwt: A dot-separated JWT string (`header.payload.signature`).
    /// - Returns: Decoded payload as a `[String: Any]` dictionary, or empty on failure.
    private func decodeJWTClaims(_ jwt: String) -> [String: Any] {
        let parts = jwt.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3 else { return [:] }
        var base64 = String(parts[1])
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        // Add padding if needed (JWT uses unpadded base64url).
        let remainder = base64.count % 4
        if remainder != 0 { base64 += String(repeating: "=", count: 4 - remainder) }
        guard let data = Data(base64Encoded: base64),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            logger.error("Failed to decode JWT payload")
            return [:]
        }
        return json
    }

    /// Maps a list of Bitwarden 2FA provider type numbers to a `TwoFactorMethod`.
    ///
    /// Only TOTP (provider 0) is supported in v1.  Any other combination returns `.unsupported`.
    func twoFactorMethod(from providers: [Int]) -> TwoFactorMethod {  // Internal, not private: used by the extensions in AuthRepositoryImpl+*.swift.
        if providers.contains(0) { return .authenticatorApp }
        let names = providers.map { String($0) }.joined(separator: ", ")
        return .unsupported(name: names)
    }
}

// MARK: - TokenResponse helpers

private extension TokenResponse {
    /// Extracts `KdfParams` from the token response fields.
    func kdfParams(environment _: ServerEnvironment) -> KdfParams {
        let type: KdfType = (kdf == 1) ? .argon2id : .pbkdf2
        return KdfParams(
            type:        type,
            iterations:  kdfIterations ?? 600_000,
            memory:      kdfMemory,
            parallelism: kdfParallelism
        )
    }
}

// MARK: - ResumeOnce

/// Resumes a continuation exactly once, from whichever comes first: the awaited result or
/// cancellation. A result that arrives before the continuation is installed is kept.
nonisolated final class ResumeOnce: @unchecked Sendable {  // Internal, not private: AuthRepositoryImpl+Unlock.swift uses it.
    // @unchecked: all state is guarded by `lock`.
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Error>?
    private var outcome: Result<Void, Error>?

    func install(_ continuation: CheckedContinuation<Void, Error>) {
        lock.lock()
        if let outcome {
            lock.unlock()
            continuation.resume(with: outcome)
            return
        }
        self.continuation = continuation
        lock.unlock()
    }

    func resolve(_ result: Result<Void, Error>) {
        lock.lock()
        guard outcome == nil else { lock.unlock(); return }
        outcome = result
        let waiting = continuation
        continuation = nil
        lock.unlock()
        waiting?.resume(with: result)
    }
}

// MARK: - Security confirmations

/// A question the user must answer before a security-relevant change is accepted.
nonisolated struct SecurityConfirmation: Identifiable, Sendable, Equatable {
    let id = UUID()
    let title: String
    let message: String
    let confirmTitle: String
}

nonisolated enum CoreSecurityError: LocalizedError, Equatable {
    case kdfDowngradeRejected

    var errorDescription: String? {
        switch self {
        case .kdfDowngradeRejected:
            "Sign-in stopped: the server asked for weaker master password protection than before. Nothing derived from your password was sent."
        }
    }
}
