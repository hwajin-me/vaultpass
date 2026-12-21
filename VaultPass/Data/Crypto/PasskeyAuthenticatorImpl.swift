import Foundation
import CryptoKit
import Security

/// CryptoKit owns key memory. Imported handles keep only encrypted PKCS#8 until signing.
nonisolated final class CryptoKitPasskeyCredential: PasskeyCredential {
    let credentialId: Data
    let rpId: String
    let userHandle: Data
    let userName: String
    let userDisplayName: String
    let discoverable: Bool
    let counter: UInt32
    private let generatedKey: P256.Signing.PrivateKey?
    private let encryptedKey: String?
    private let keys: CryptoKeys?

    init(id: Data, rpId: String, userHandle: Data, userName: String, userDisplayName: String,
         counter: UInt32 = 0, discoverable: Bool = true, key: P256.Signing.PrivateKey? = nil,
         encryptedKey: String? = nil, keys: CryptoKeys? = nil) {
        credentialId = id; self.rpId = rpId; self.userHandle = userHandle
        self.userName = userName; self.userDisplayName = userDisplayName; self.counter = counter
        self.discoverable = discoverable
        generatedKey = key; self.encryptedKey = encryptedKey; self.keys = keys
    }

    /// Goal: confine decrypted signing material to Data and the operation lifetime.
    /// RFC 5208 §5 PKCS#8, RFC 4648 §5 base64url; EncString authenticates before decrypt.
    /// Explicit Data buffers are wiped; Swift/CryptoKit may retain internal copies.
    func withPrivateKey<T>(_ operation: (P256.Signing.PrivateKey) throws -> T) throws -> T {
        if let generatedKey { return try operation(generatedKey) }
        guard let encryptedKey, let keys else { throw PasskeyError.invalidStoredCredential }
        var encoded = try EncString(string: encryptedKey).decrypt(keys: keys)
        defer { encoded.wipe() }
        guard var der = PasskeyCredentialMapper.decodeBase64URL(encoded) else {
            throw PasskeyError.invalidStoredCredential
        }
        defer { der.wipe() }
        return try operation(P256.Signing.PrivateKey(derRepresentation: der))
    }
}

nonisolated struct PasskeyAuthenticatorImpl: PasskeyAuthenticator {
    /// Goal: RP-bound ES256 registration, WebAuthn L3 §§6.1, 6.5.4; COSE RFC 9053 §7.1.
    /// UP/UV rely on the caller's completed OS authorization. BE/BS are both set because
    /// these credentials are exportable and stored in a synced vault (Bitwarden policy).
    /// TODO: verify Bitwarden's current AAGUID/policy against public source when permitted.
    /// Zero AAGUID avoids claiming another authenticator's identity without verification.
    private let userVerified: Bool
    init(userVerified: Bool = false) { self.userVerified = userVerified }
    /// UV describes verification for this request, never a cached unlock.
    static func flags(registration: Bool, verified: Bool) -> UInt8 {
        (registration ? 0x59 : 0x19) | (verified ? 0x04 : 0)
    }

    func makeCredential(rpId: String, userHandle: Data, userName: String, userDisplayName: String,
                        clientDataHash: Data, excludeCredentials: [Data],
                        existingCredentials: [any PasskeyCredential]) throws -> PasskeyRegistration {
        guard !rpId.isEmpty, clientDataHash.count == 32, (1...64).contains(userHandle.count) else {
            throw PasskeyError.invalidRequest
        }
        guard !existingCredentials.contains(where: { PasskeyRPID.matches($0.rpId, rpId) && excludeCredentials.contains($0.credentialId) }) else {
            throw PasskeyError.excludedCredential
        }
        var id = Data(count: 16)
        let status = id.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, 16, $0.baseAddress!) }
        guard status == errSecSuccess else { throw PasskeyError.invalidRequest }
        let key = P256.Signing.PrivateKey()
        let xy = key.publicKey.x963Representation
        let cose = CBORValue.map([
            (.unsigned(1), .unsigned(2)), (.unsigned(3), .negative(-7)),
            (.negative(-1), .unsigned(1)), (.negative(-2), .bytes(xy[1..<33])),
            (.negative(-3), .bytes(xy[33..<65]))]).encoded
        let auth = authenticatorData(rpId: rpId, flags: Self.flags(registration: true, verified: userVerified), counter: 0)
            + Data(repeating: 0, count: 16) + Data([0, 16]) + id + cose
        let attestation = CBORValue.map([(.text("fmt"), .text("none")),
            (.text("attStmt"), .map([])), (.text("authData"), .bytes(auth))]).encoded
        return PasskeyRegistration(attestationObject: attestation, credentialId: id, authenticatorData: auth,
            credential: CryptoKitPasskeyCredential(id: id, rpId: rpId, userHandle: userHandle,
                userName: userName, userDisplayName: userDisplayName, key: key))
    }

    /// Goal: bind a verified user's assertion to RP + client challenge; WebAuthn L3
    /// §§6.1, 6.3.3, 6.5.4. CryptoKit ES256 returns ASN.1 DER ECDSA, never raw r||s.
    /// Synced Bitwarden credentials initialized at zero remain zero. Legacy nonzero
    /// counters increment with overflow rejection; use PasskeyAssertionUseCase to
    /// durably enqueue that increment before releasing the result.
    func getAssertion(rpId: String, clientDataHash: Data, allowCredentials: [Data],
                      credential: any PasskeyCredential) throws -> PasskeyAssertion {
        guard !rpId.isEmpty, clientDataHash.count == 32 else { throw PasskeyError.invalidRequest }
        guard let stored = credential as? CryptoKitPasskeyCredential, PasskeyRPID.matches(stored.rpId, rpId),
              (allowCredentials.isEmpty ? stored.discoverable : allowCredentials.contains(stored.credentialId)) else {
            throw PasskeyError.credentialNotAllowed
        }
        guard stored.counter < UInt32.max else { throw PasskeyError.counterOverflow }
        let counter = stored.counter == 0 ? 0 : stored.counter + 1
        let auth = authenticatorData(rpId: rpId, flags: Self.flags(registration: false, verified: userVerified), counter: counter)
        let signature = try stored.withPrivateKey { try $0.signature(for: auth + clientDataHash).derRepresentation }
        return PasskeyAssertion(authenticatorData: auth, signature: signature, userHandle: stored.userHandle, counter: counter)
    }

    /// Goal: RP isolation and unambiguous flags/counter serialization, WebAuthn L3 §6.1.
    /// SHA-256 is provided by CryptoKit; signCount is network byte order.
    private func authenticatorData(rpId: String, flags: UInt8, counter: UInt32) -> Data {
        Data(SHA256.hash(data: Data(rpId.utf8))) + Data([flags])
            + Data((0..<4).reversed().map { UInt8(truncatingIfNeeded: counter >> ($0 * 8)) })
    }
}
