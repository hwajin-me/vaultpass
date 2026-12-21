import Foundation

/// Manages authentication, session storage, and vault key lifecycle.
/// Implemented by `AuthRepositoryImpl` in the Data layer.
protocol AuthRepository: AnyObject {

    // MARK: - Server configuration

    /// The currently configured server environment, or nil if not yet set.
    var serverEnvironment: ServerEnvironment? { get }

    /// Validates that `urlString` is a well-formed http/https URL.
    /// - Throws: `AuthError.invalidURL` if the URL cannot be parsed or has no host.
    func validateServerURL(_ urlString: String) throws

    /// Persists `environment` and configures the API client base URL.
    func setServerEnvironment(_ environment: ServerEnvironment) async throws

    /// Stores an authenticated SSO session while keeping the vault locked.
    func completeSSO(code: String, verifier: String) async throws -> Account

    // MARK: - Login

    /// Performs the full login flow:
    /// 1. POST `/accounts/prelogin` → fetch KDF params.
    /// 2. Derive master key locally (PBKDF2 or Argon2id).
    /// 3. POST `/connect/token` → obtain access + refresh tokens.
    /// 4. Persist tokens + encrypted user key in Keychain.
    ///
    /// - Security goal: `masterPassword` is `Data` so the caller can zero the bytes
    ///   after the call returns, reducing heap exposure (Constitution §III).
    /// - Returns: `.success(Account)` or `.requiresTwoFactor(method:)`.
    /// - Throws: `AuthError` on network or credential failure.
    func loginWithPassword(email: String, masterPassword: Data) async throws -> LoginResult

    /// Completes a pending TOTP two-factor challenge.
    /// - Parameters:
    ///   - code: The 6-digit TOTP code from the user's authenticator app.
    ///   - rememberDevice: When true, the server suppresses future 2FA prompts for this device.
    /// - Returns: The authenticated `Account`.
    /// - Throws: `AuthError.invalidTwoFactorCode` on wrong code.
    func loginWithTOTP(code: String, rememberDevice: Bool) async throws -> Account

    /// Cancels a pending TOTP challenge and discards the in-memory `PendingTwoFactor`
    /// state (stretched keys + password hash) held from the initial password login step.
    ///
    /// - Security goal: without this call the derived key material lives in memory until
    ///   the next login attempt or app restart (Constitution §III). Call this whenever the
    ///   user dismisses the TOTP prompt without submitting a code.
    func cancelTwoFactor()

    // MARK: - Unlock

    /// Re-derives the symmetric key from `masterPassword` using stored KDF params.
    /// No network request is made — purely local crypto.
    ///
    /// - Security goal: `masterPassword` is `Data` so the caller can zero the bytes
    ///   after the call returns (Constitution §III).
    /// - Returns: The unlocked `Account`.
    /// - Throws: `AuthError.invalidCredentials` on wrong password.
    func unlockWithPassword(_ masterPassword: Data) async throws -> Account

    /// Confirms that `password` is the master password of the unlocked session, without
    /// changing the session. Used to re-prompt before revealing a protected item.
    ///
    /// - Security goal: someone at an unlocked Mac cannot reveal a re-prompt item without
    ///   knowing the master password. Failed attempts are throttled.
    /// - Throws: `AuthError.invalidCredentials` for a wrong password,
    ///   `AuthError.verificationRateLimited` while throttled, and
    ///   `AuthError.verificationUnavailable` when the check cannot run (vault locked,
    ///   session data unreadable). Only the first counts towards throttling.
    func verifyMasterPassword(_ password: Data) async throws

    // MARK: - Session

    /// Returns the stored `Account` from Keychain, or nil if no session exists.
    func storedAccount() -> Account?

    /// Clears all per-user Keychain keys and resets in-memory state.
    /// Called on explicit sign-out. Triggers transition to blank `LoginView`.
    func signOut() async throws

    // MARK: - Lock

    /// Releases decrypted key material from `VaultPassCryptoServiceImpl`.
    /// Does NOT clear Keychain tokens — session survives lock/unlock.
    func lockVault() async

    // MARK: - Biometric unlock

    /// Whether the device hardware supports biometric authentication, regardless of the
    /// user preference. Used by enrollment-offer logic which must check capability
    /// independently of whether the feature is enabled.
    var deviceBiometricCapable: Bool { get }

    /// Whether biometric unlock is available (enabled in preferences AND device supports biometrics).
    /// Fast synchronous check suitable for UI binding — does NOT read the Keychain.
    var biometricUnlockAvailable: Bool { get }

    /// Touch ID is set up but waits for the master password: the "Require master password"
    /// interval (Settings > Security) has run out. The unlock screen explains it.
    var biometricPausedForPassword: Bool { get }

    /// Stores the current vault symmetric key in a biometric-protected Keychain item.
    /// Requires the vault to be unlocked (keys in memory).
    /// - Throws: `AuthError.biometricUnavailable` if the vault is locked.
    func enableBiometricUnlock() async throws

    /// Deletes the biometric Keychain item and clears the preference.
    func disableBiometricUnlock() async throws

    /// Reads the vault key from the biometric Keychain item and unlocks the vault.
    /// - Returns: The unlocked `Account`.
    /// - Throws: `AuthError.biometricInvalidated` if biometric enrollment changed.
    func unlockWithBiometrics() async throws -> Account

    // MARK: Never lock

    /// "Never lock" is on for the active account on this device.
    var neverLockEnabled: Bool { get }

    /// The vault can open now without a prompt. False after a lock by hand, until the next unlock.
    var canUnlockAutomatically: Bool { get }

    /// Keeps the vault key on this device so nothing asks for it again, or deletes it.
    /// Turning it on requires an unlocked vault.
    func setNeverLock(_ enabled: Bool) async throws

    /// Opens the vault with the kept key.
    func unlockAutomatically() async throws -> Account

    /// Deletes the kept key because the user locked the vault; the choice itself stays on.
    func pauseAutomaticUnlock() throws

    /// Keeps the key again after an unlock. Does nothing when "Never lock" is off.
    func resumeAutomaticUnlock() async throws

    /// "Fill without verification" (`SilentAutoFill`): lets AutoFill open the vault without a
    /// prompt while it is unlocked, for the kinds chosen in settings, or takes that away.
    /// `expires`: when the app will treat the session as locked although it is not running
    /// (iOS in the background); nil while the app itself locks on time.
    func refreshAutoFillGrant(expires: Date?) async
}

extension AuthRepository {
    /// Test doubles and repositories without the interval never pause Touch ID.
    var biometricPausedForPassword: Bool { false }

    /// Fixtures without "Never lock" always need an unlock.
    var neverLockEnabled: Bool { false }
    var canUnlockAutomatically: Bool { false }
    func setNeverLock(_ enabled: Bool) async throws { throw AuthError.biometricUnavailable }
    func unlockAutomatically() async throws -> Account { throw AuthError.biometricItemNotFound }
    func pauseAutomaticUnlock() throws {}
    func resumeAutomaticUnlock() async throws {}
    func refreshAutoFillGrant(expires: Date?) async {}
}

// MARK: - Supporting types

nonisolated enum LoginResult {
    case success(Account)
    case requiresTwoFactor(TwoFactorMethod)
}

/// Two-factor methods supported in v1. Only `authenticatorApp` (TOTP) is handled;
/// all others surface as `unsupported` with the method name for a clear error message.
nonisolated enum TwoFactorMethod {
    case authenticatorApp
    case unsupported(name: String)
}

nonisolated enum AuthError: Error, LocalizedError, Equatable {
    case invalidCredentials
    case invalidTwoFactorCode
    case invalidURL
    case serverUnreachable
    case unrecognizedServer
    case networkUnavailable
    case unsupported2FAMethod(String)
    /// Biometric Keychain item was invalidated due to fingerprint enrollment change.
    case biometricInvalidated
    /// Biometric Keychain item was deleted externally (Keychain Access, reinstall, etc.).
    /// Distinct from `biometricInvalidated` — no error is shown; the app silently falls back.
    case biometricItemNotFound
    /// Biometric unlock cannot be enabled — vault is locked (keys not in memory).
    case biometricUnavailable
    /// Master password re-prompt: too many wrong attempts in a short time.
    case verificationRateLimited
    /// Master password re-prompt could not run (vault locked, session data unreadable).
    /// Distinct from `invalidCredentials`: the password was not judged wrong.
    case verificationUnavailable

    var errorDescription: String? {
        switch self {
        case .invalidCredentials:
            return "Invalid email or master password. Check your email and master password."
        case .invalidTwoFactorCode:
            return "Invalid two-factor code. Please try again."
        case .invalidURL:
            return "Invalid server URL. Make sure to include https://."
        case .serverUnreachable:
            return "Cannot reach the server. Verify the URL and check your connection."
        case .unrecognizedServer:
            return "This server doesn't appear to be a Bitwarden instance."
        case .networkUnavailable:
            return "No internet connection. Check your network connection."
        case .unsupported2FAMethod(let name):
            return "Two-factor method '\(name)' is not supported. Use an authenticator app."
        case .biometricInvalidated:
            return "Your Touch ID settings have changed. Please enter your master password to continue."
        case .biometricItemNotFound:
            // Intentionally nil — this error is handled silently in UnlockViewModel.
            return nil
        case .biometricUnavailable:
            return "Biometric unlock is not available. Please unlock with your master password."
        case .verificationRateLimited:
            return "Too many attempts. Wait a few seconds, then try again."
        case .verificationUnavailable:
            return "Your master password can't be checked right now. Lock VaultPass, unlock it again, and retry."
        }
    }
}

extension AuthRepository {
    func completeSSO(code: String, verifier: String) async throws -> Account { throw SSOError.unavailable }
}
