import Foundation

extension AuthRepositoryImpl {
    func completeSSO(code: String, verifier: String) async throws -> Account {
        guard let api = apiClient as? any SSOAPIClient, let environment = serverEnvironment else { throw SSOError.unavailable }
        let generation = unlockGeneration
        let previousID = loadedUserId
        let token = try await api.ssoToken(code: code, verifier: verifier, deviceIdentifier: deviceIdentifier())
        let claims = try SSOIdentity.claims(token.accessToken)
        guard let email = token.email ?? claims["email"] as? String,
              let remoteID = token.userId ?? claims["sub"] as? String,
              let key = token.key, !key.isEmpty,
              let refresh = token.refreshToken, !refresh.isEmpty, !token.accessToken.isEmpty else { throw SSOError.unavailable }
        let prelogin = try await apiClient.preLogin(email: email)
        try await acceptKdf(prelogin.kdfParams, email: email, environment: environment)
        guard generation == unlockGeneration, previousID == loadedUserId, environment == serverEnvironment, !Task.isCancelled else { throw SyncError.sessionChanged }
        guard !(await crypto.isUnlocked) else { throw SSOError.unavailable }
        await apiClient.clearAccessToken()
        guard generation == unlockGeneration, previousID == loadedUserId, environment == serverEnvironment, !Task.isCancelled else { throw SyncError.sessionChanged }
        // Do not derive keys or mark password unlock: the next screen must ask for the master password.
        let userID = accountRegistry.localID(serverUserID: remoteID, origin: AccountRegistry.origin(of: environment.base))
        let name = token.name ?? claims["name"] as? String
        let knownAccounts = accountRegistry.accountIDs()
        try writeString(token.accessToken, key: KeychainKey.user(userID, "accessToken"))
        try writeString(refresh, key: KeychainKey.user(userID, "refreshToken"))
        try writeString(key, key: KeychainKey.user(userID, "encUserKey"))
        try writeString(email, key: KeychainKey.user(userID, "email"))
        if let name { try writeString(name, key: KeychainKey.user(userID, "name")) }
        try keychain.write(data: JSONEncoder().encode(prelogin.kdfParams), key: KeychainKey.user(userID, "kdfParams"))
        try keychain.write(data: JSONEncoder().encode(environment), key: KeychainKey.user(userID, "serverEnvironment"))
        try writeString(userID, key: KeychainKey.activeUserId)
        // As in `finalizeSession`: an account added beside others has not enrolled Touch ID, and the
        // previous account's state must not apply to it.
        if !knownAccounts.isEmpty, !knownAccounts.contains(userID) {
            try writeString("0", key: KeychainKey.user(userID, "biometricUnlock"))
        }
        try accountRegistry.add(userID)
        activeBiometricEnrolled = biometricEnrollment(for: userID)
        activePasswordUnlockAt = passwordUnlockDate(for: userID)
        loadedAccountIDs = accountRegistry.accountIDs()
        isAddingAccount = false
        addingFromAccountID = nil
        await onAccountChanged?()
        // Keep the API locked as well; unlockWithPassword restores the token after key derivation.
        return Account(userId: userID, email: email, name: name, serverEnvironment: environment)
    }
}

nonisolated enum SSOIdentity {
    static func claims(_ token: String) throws -> [String: Any] {
        // Identity metadata only, from the configured TLS token endpoint, never authorization.
        let pieces = token.split(separator: ".", omittingEmptySubsequences: false)
        guard pieces.count == 3 else { throw SSOError.unavailable }
        var payload = String(pieces[1]).replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        payload += String(repeating: "=", count: (4 - payload.count % 4) % 4)
        guard let data = Data(base64Encoded: payload), let claims = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw SSOError.unavailable }
        return claims
    }
}
