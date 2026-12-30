import Combine
import Foundation
import os.log

// MARK: - LoginFlowState

/// State machine driving the root view transition.
enum LoginFlowState: Equatable {
    case login
    case loading
    case totpPrompt
    case syncing(message: String)
    case vault
}

// MARK: - LoginViewModel

/// ViewModel for the login + 2FA + sync flow (User Story 1).
///
/// The Presentation layer uses the Domain protocols directly (`AuthRepository`, `SyncUseCase`)
/// so it can report per-step progress to the UI.  No Data-layer types are imported here.
@MainActor
final class LoginViewModel: ObservableObject {

    // MARK: - Published state

    @Published var serverURL:    String = ""
    @Published var email:        String = ""
    @Published var password:     String = ""
    @Published var errorMessage: String?
    @Published private(set) var flowState: LoginFlowState = .login

    var latestSyncResult: SyncResult? { loginUseCase.latestSyncResult }

    /// AppContainer supplies the SSO coordinator and routes this account to the unlock screen.
    var ssoLogin: (any SSOLogin)?
    var onSSOAuthenticated: ((Account) -> Void)?
    @Published var ssoIdentifier = ""
    @Published private(set) var ssoAvailable = false
    @Published private(set) var ssoDirect = false
    private var ssoTask: Task<Void, Never>?

    func discoverSSO() async {
        ssoTask?.cancel()
        ssoLogin?.cancel()
        ssoAvailable = false
        ssoDirect = false
        guard let ssoLogin, onSSOAuthenticated != nil, let url = URL(string: serverURL), url.scheme == "https",
              let host = url.host, url.user == nil, url.password == nil else { return }
        let server = serverURL
        ssoIdentifier = AppDefaults.store.string(forKey: "vaultpass.sso.identifier." + server) ?? ""
        do { try await Task.sleep(for: .milliseconds(400)) } catch { return }
        guard server == serverURL, !Task.isCancelled else { return }
        let official = ["bitwarden.com", "vault.bitwarden.com", "bitwarden.eu", "vault.bitwarden.eu"].contains(host.lowercased())
        if official { ssoAvailable = true; return }
        do {
            try await ssoLogin.discover(serverURL: server, identifier: "vaultpass")
            guard server == serverURL, !Task.isCancelled else { return }
            ssoDirect = true
            ssoAvailable = true
        } catch is CancellationError { return }
        catch SSOError.unavailable {
            // The server answered but refused the probe identifier. Self-hosted Bitwarden with
            // enterprise SSO does this, so the identifier entry is offered, collapsed. A server
            // without SSO refuses again on sign-in before any browser opens.
            guard server == serverURL, !Task.isCancelled else { return }
            ssoAvailable = true
        } catch {
            // Unreachable host or a network failure: nothing is known about SSO, so nothing is shown.
            return
        }
    }

    func signInWithSSO() {
        guard let ssoLogin, let onSSOAuthenticated, flowState == .login else { return }
        let server = serverURL
        let identifier = ssoDirect ? "vaultpass" : ssoIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !identifier.isEmpty else { errorMessage = "Enter your organization identifier."; return }
        let attempt = generation
        errorMessage = nil
        password = ""
        flowState = .loading
        ssoTask = Task {
            do {
                let account = try await ssoLogin.execute(serverURL: server, identifier: identifier)
                guard attempt == generation, !Task.isCancelled else { return }
                guard server == serverURL else { flowState = .login; return }
                if !ssoDirect { AppDefaults.store.set(identifier, forKey: "vaultpass.sso.identifier." + server) }
                flowState = .login
                onSSOAuthenticated(account)
            } catch {
                guard attempt == generation, !Task.isCancelled else { return }
                flowState = .login
                if let safe = error as? SSOError { errorMessage = safe.localizedDescription }
                else { errorMessage = "Single sign-on failed. Check your server and organization identifier, then try again." }
            }
        }
    }

    private var loginTask: Task<Void, Never>?
    private var generation = 0

    /// Abandons a sign-in in progress because the vault locked or the user signed out.
    ///
    /// The login task is cancelled (its network requests stop) and its late result is ignored;
    /// `RootViewModel` then locks any keys it loaded. The form returns to its idle state so the
    /// next time it is shown it is not stuck on a spinner.
    func invalidate() {
        generation += 1
        ssoTask?.cancel()
        ssoLogin?.cancel()
        loginTask?.cancel()
        loginUseCase.cancelTOTP()
        password = ""
        if flowState != .login { flowState = .login }
    }

    /// Waits for an abandoned sign-in to stop. The login task never waits on the caller.
    func finishInvalidation() async {
        await loginTask?.value
        await ssoTask?.value
    }

    // MARK: - Dependencies

    private let loginUseCase: any LoginUseCase
    private let logger = Logger(subsystem: "com.vaultpass", category: "LoginViewModel")

    // MARK: - Init

    init(loginUseCase: any LoginUseCase) {
        self.loginUseCase = loginUseCase
        self.email = AppDefaults.store.string(forKey: "vaultpass.lastSignInEmail") ?? ""
    }

    // MARK: - Actions

    /// Validates credentials and initiates the login sequence.
    func signIn() {
        logger.info("Sign-in flow started")
        errorMessage = nil
        flowState    = .loading

        // Convert the password String to Data at this boundary — the only place the
        // String-to-bytes conversion happens. `Data` can be zeroed after the KDF call;
        // `String` cannot (Constitution §III).
        // Reject empty password here to match the UI's disabled-button guard.
        // The Task below must never be spawned with an empty credential.
        guard var passwordData = password.data(using: .utf8), !passwordData.isEmpty else {
            errorMessage = "Invalid password encoding."
            flowState    = .login
            return
        }

        let attempt = generation
        loginTask = Task {
            defer { passwordData.wipe() }
            do {
                let result = try await loginUseCase.execute(
                    serverURL:      serverURL,
                    email:          email,
                    masterPassword: passwordData
                )

                guard attempt == generation, !Task.isCancelled else { return }
                switch result {
                case .success:
                    // Clear the password field so the plaintext does not linger in
                    // the published property (and therefore the SwiftUI state graph).
                    password  = ""
                    flowState = .vault

                case .requiresTwoFactor(let method):
                    guard case .authenticatorApp = method else {
                        if case .unsupported(let name) = method {
                            throw AuthError.unsupported2FAMethod(name)
                        }
                        throw AuthError.invalidCredentials
                    }
                    password  = ""
                    flowState = .totpPrompt
                }

            } catch let err as AuthError {
                guard attempt == generation, !Task.isCancelled else { return }
                logger.error("Sign-in failed: \(err.localizedDescription, privacy: .public)")
                if case .invalidCredentials = err {} else { password = "" }
                errorMessage = err.errorDescription
                flowState    = .login
            } catch is CancellationError {
                // Abandoned (lock, sign-out, or the vault changed while it was decrypting):
                // not a failure to show. The form stays usable for another attempt.
                guard attempt == generation, !Task.isCancelled else { return }
                logger.info("Sign-in was cancelled")
                flowState = .login
            } catch {
                guard attempt == generation, !Task.isCancelled else { return }
                logger.error("Sign-in failed: \(error.localizedDescription, privacy: .public)")
                password = ""
                errorMessage = error.localizedDescription
                flowState    = .login
            }
        }
    }

    /// Cancels the pending TOTP challenge and returns to the login screen.
    func cancelTOTP() {
        loginUseCase.cancelTOTP()
        flowState = .login
    }

    /// Completes a pending TOTP 2FA challenge.
    func submitTOTP(code: String, rememberDevice: Bool) {
        logger.info("TOTP submission started")
        errorMessage = nil
        flowState    = .loading

        let attempt = generation
        loginTask = Task {
            do {
                let _ = try await loginUseCase.completeTOTP(code: code, rememberDevice: rememberDevice)
                guard attempt == generation, !Task.isCancelled else { return }
                flowState = .vault
            } catch let err as AuthError {
                guard attempt == generation, !Task.isCancelled else { return }
                logger.error("TOTP submission failed: \(err.localizedDescription, privacy: .public)")
                errorMessage = err.errorDescription
                flowState    = .totpPrompt
            } catch is CancellationError {
                // As for sign-in: cancelled, not failed. The session's keys were dropped by the
                // lock that cancelled it, so the form starts over.
                guard attempt == generation, !Task.isCancelled else { return }
                logger.info("Two-step sign-in was cancelled")
                flowState = .login
            } catch {
                guard attempt == generation, !Task.isCancelled else { return }
                logger.error("TOTP submission failed: \(error.localizedDescription, privacy: .public)")
                errorMessage = error.localizedDescription
                // A revoked session consumed the 2FA challenge; another code cannot finish it.
                flowState    = (error as? SyncError) == .unauthorized ? .login : .totpPrompt
            }
        }
    }
}

#if DEBUG
extension LoginViewModel {
    static func sample(error: Bool = false, direct: Bool = false) -> LoginViewModel {
        let model = LoginViewModel(loginUseCase: LockedFixtureLogin())
        model.serverURL = "https://vault.example.com"
        model.email = "alex@example.com"
        model.ssoAvailable = true
        model.ssoDirect = direct
        if error { model.errorMessage = "The server is offline. Try again later." }
        return model
    }
}
#endif
