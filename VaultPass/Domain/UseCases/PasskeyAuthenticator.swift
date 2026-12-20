import Foundation

/// Data-owned key handle. Never exposes private key bytes to Domain or Presentation.
nonisolated protocol PasskeyCredential: Sendable {
    var credentialId: Data { get }
    var rpId: String { get }
    var userHandle: Data { get }
    var counter: UInt32 { get }
    var discoverable: Bool { get }
}

nonisolated struct PasskeyRegistration: Sendable {
    let attestationObject: Data
    let credentialId: Data
    let authenticatorData: Data
    let credential: any PasskeyCredential
}

nonisolated struct PasskeyAssertion: Sendable {
    let authenticatorData: Data
    let signature: Data
    let userHandle: Data
    /// Persist this counter before returning the assertion; zero remains zero.
    let counter: UInt32
}

nonisolated enum PasskeyError: Error, Equatable {
    case invalidRequest, excludedCredential, credentialNotAllowed, invalidStoredCredential, counterOverflow
}

/// Caller MUST validate the OS request's relying party and complete user presence +
/// verification before calling. These synchronous crypto APIs cannot establish either.
/// Pass the complete RP credential snapshot to registration to enforce exclusions.
nonisolated protocol PasskeyAuthenticator: Sendable {
    func makeCredential(rpId: String, userHandle: Data, userName: String, userDisplayName: String,
                        clientDataHash: Data, excludeCredentials: [Data],
                        existingCredentials: [any PasskeyCredential]) throws -> PasskeyRegistration
    func getAssertion(rpId: String, clientDataHash: Data, allowCredentials: [Data],
                      credential: any PasskeyCredential) throws -> PasskeyAssertion
}

/// Deletes one credential while preserving encrypted sibling passkeys and item fields.
protocol RemovePasskeyUseCase {
    func execute(itemId: String, credentialId: Data) async throws
}

protocol PasskeyRemovalRepository: Sendable {
    func removePasskey(itemId: String, credentialId: Data) async throws
}


/// Persists signCount before releasing a signature (WebAuthn Level 3 §§6.1.1,
/// 6.3.3). A failed durable write must fail the assertion. Zero counters stay zero.
nonisolated struct PasskeyAssertionUseCase {
    let authenticator: any PasskeyAuthenticator
    let enqueueCounter: (UInt32) async throws -> Void

    func execute(rpId: String, clientDataHash: Data, allowCredentials: [Data],
                 credential: any PasskeyCredential) async throws -> PasskeyAssertion {
        let result = try authenticator.getAssertion(rpId: rpId, clientDataHash: clientDataHash,
                                                   allowCredentials: allowCredentials, credential: credential)
        if result.counter != 0 { try await enqueueCounter(result.counter) }
        return result
    }
}

/// The COSE algorithms (RFC 9053) this authenticator can create keys for.
nonisolated enum PasskeyAlgorithms {
    static let es256 = -7

    /// An empty list is a request without pubKeyCredParams: WebAuthn then defaults to ES256 and RS256.
    static func supportsES256(_ requested: [Int]) -> Bool {
        requested.isEmpty || requested.contains(es256)
    }
}
