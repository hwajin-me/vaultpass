import XCTest
import CryptoKit
@testable import VaultPass

@MainActor
final class PasskeyCoreTests: XCTestCase {
    func testRPAllowListExclusionsAndRequestUV() throws {
        let plain = PasskeyAuthenticatorImpl()
        let hash = Data(repeating: 1, count: 32)
        let made = try plain.makeCredential(rpId: "Example.com", userHandle: Data([1]), userName: "u", userDisplayName: "u", clientDataHash: hash, excludeCredentials: [], existingCredentials: [])
        // RP IDs are domains, so a different spelling of the same one is the same RP; the
        // signed rpIdHash is always taken from the requested spelling, which the RP checks.
        let folded = try plain.getAssertion(rpId: "example.com", clientDataHash: hash, allowCredentials: [], credential: made.credential)
        XCTAssertEqual(folded.authenticatorData.prefix(32), Data(SHA256.hash(data: Data("example.com".utf8))))
        XCTAssertThrowsError(try plain.getAssertion(rpId: "login.example.com", clientDataHash: hash, allowCredentials: [], credential: made.credential))
        XCTAssertThrowsError(try plain.getAssertion(rpId: "Example.com", clientDataHash: hash, allowCredentials: [Data([9])], credential: made.credential))
        XCTAssertThrowsError(try plain.makeCredential(rpId: "Example.com", userHandle: Data([1]), userName: "u", userDisplayName: "u", clientDataHash: hash, excludeCredentials: [made.credentialId], existingCredentials: [made.credential]))
        let assertion = try plain.getAssertion(rpId: "Example.com", clientDataHash: hash, allowCredentials: [], credential: made.credential)
        XCTAssertEqual(assertion.authenticatorData[32] & 4, 0)
        let verified = try PasskeyAuthenticatorImpl(userVerified: true).getAssertion(rpId: "Example.com", clientDataHash: hash, allowCredentials: [made.credentialId], credential: made.credential)
        XCTAssertEqual(verified.authenticatorData[32] & 4, 4)
        XCTAssertEqual(verified.userHandle, Data([1]))
    }
    func testAssertionUseCasePersistsBeforeReturningAndFailsOnWriteError() async throws {
        let credential = CryptoKitPasskeyCredential(id: Data([1]), rpId: "example.com",
            userHandle: Data([1]), userName: "u", userDisplayName: "U", counter: 41, key: P256.Signing.PrivateKey())
        var persisted: UInt32?
        let useCase = PasskeyAssertionUseCase(authenticator: PasskeyAuthenticatorImpl(), enqueueCounter: { persisted = $0 })
        let result = try await useCase.execute(rpId: "example.com", clientDataHash: Data(repeating: 0, count: 32), allowCredentials: [], credential: credential)
        XCTAssertEqual(persisted, 42)
        XCTAssertEqual(result.counter, 42)
        let failing = PasskeyAssertionUseCase(authenticator: PasskeyAuthenticatorImpl(), enqueueCounter: { _ in throw PendingPasskeyChangeError.revoked })
        do {
            _ = try await failing.execute(rpId: "example.com", clientDataHash: Data(repeating: 0, count: 32), allowCredentials: [], credential: credential)
            XCTFail("Assertion escaped failed persistence")
        } catch PendingPasskeyChangeError.revoked {}
    }

    func testAssertionUseCaseSkipsZeroCounter() async throws {
        let made = try PasskeyAuthenticatorImpl().makeCredential(rpId: "example.com", userHandle: Data([1]), userName: "u", userDisplayName: "U", clientDataHash: Data(repeating: 0, count: 32), excludeCredentials: [], existingCredentials: [])
        let useCase = PasskeyAssertionUseCase(authenticator: PasskeyAuthenticatorImpl(), enqueueCounter: { _ in XCTFail("Zero counter enqueued") })
        let result = try await useCase.execute(rpId: "example.com", clientDataHash: Data(repeating: 0, count: 32), allowCredentials: [], credential: made.credential)
        XCTAssertEqual(result.counter, 0)
    }

    func testCBORAppendixAAndCanonicalMaps() throws {
        XCTAssertEqual(CBORValue.unsigned(0).encoded, Data([0]))
        XCTAssertEqual(CBORValue.unsigned(23).encoded, Data([23]))
        XCTAssertEqual(CBORValue.unsigned(24).encoded, Data([0x18, 0x18]))
        XCTAssertEqual(CBORValue.unsigned(1000).encoded, Data([0x19, 0x03, 0xe8]))
        XCTAssertEqual(CBORValue.unsigned(1_000_000).encoded, Data([0x1a, 0, 0x0f, 0x42, 0x40]))
        XCTAssertEqual(CBORValue.unsigned(1_000_000_000_000).encoded, Data([0x1b, 0, 0, 0, 0xe8, 0xd4, 0xa5, 0x10, 0]))
        XCTAssertEqual(CBORValue.negative(-1000).encoded, Data([0x39, 0x03, 0xe7]))
        XCTAssertEqual(CBORValue.negative(-7).encoded, Data([0x26]))
        XCTAssertEqual(CBORValue.text("a").encoded, Data([0x61, 0x61]))
        XCTAssertEqual(CBORValue.bytes(Data([1, 2])).encoded, Data([0x42, 1, 2]))
        XCTAssertEqual(CBORValue.map([(.text("b"), .unsigned(2)), (.text("a"), .unsigned(1))]).encoded,
                       Data([0xa2, 0x61, 0x61, 1, 0x61, 0x62, 2]))
    }

    func testHardCodedNoneAttestationObject() {
        // Independent fixture: zero RP hash/AAGUID, id 01, P-256 generator public key.
        let hex = "a363666d74646e6f6e656761747453746d74a0686175746844617461588500000000000000000000000000000000000000000000000000000000000000005d0000000000000000000000000000000000000000000101a50102032620012158206b17d1f2e12c4247f8bce6e563a440f277037d812deb33a0f4a13945d898c2962258204fe342e2fe1a7f9b8ee7eb4a7c0f9e162bce33576b315ececbb6406837bf51f5"
        let bytes = stride(from: 0, to: hex.count, by: 2).map { offset -> UInt8 in
            let start = hex.index(hex.startIndex, offsetBy: offset)
            return UInt8(hex[start..<hex.index(start, offsetBy: 2)], radix: 16)!
        }
        let fixture = Data(bytes)
        let auth = Data(fixture.dropFirst(30))
        XCTAssertEqual(auth.count, 133)
        XCTAssertEqual(CBORValue.map([(.text("authData"), .bytes(auth)),
            (.text("attStmt"), .map([])), (.text("fmt"), .text("none"))]).encoded, fixture)
    }

    func testCBORIntegerWidthBoundaries() {
        let vectors: [(CBORValue, [UInt8])] = [
            (.unsigned(23), [0x17]), (.unsigned(24), [0x18, 0x18]),
            (.unsigned(255), [0x18, 0xff]), (.unsigned(256), [0x19, 1, 0]),
            (.unsigned(65535), [0x19, 0xff, 0xff]), (.unsigned(65536), [0x1a, 0, 1, 0, 0]),
            (.negative(-24), [0x37]), (.negative(-25), [0x38, 0x18])]
        for (value, bytes) in vectors { XCTAssertEqual(value.encoded, Data(bytes)) }
    }

    func testBitwardenPrefixedIDAndNonDiscoverableRoundTrip() throws {
        let keys = CryptoKeys(encryptionKey: Data(repeating: 4, count: 32), macKey: Data(repeating: 5, count: 32))
        let mapper = PasskeyCredentialMapper()
        let registration = try PasskeyAuthenticatorImpl().makeCredential(rpId: "example.com", userHandle: Data([1]),
            userName: "u", userDisplayName: "U", clientDataHash: Data(repeating: 0, count: 32),
            excludeCredentials: [], existingCredentials: [])
        let raw = try mapper.encrypt(registration.credential, keys: keys)
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(raw)) as? [String: String])
        func enc(_ text: String) throws -> String { try EncString.encrypt(data: Data(text.utf8), keys: keys).toString() }
        json["credentialId"] = try enc("b64.AQID")
        json["discoverable"] = try enc("false")
        let imported = try JSONDecoder().decode(RawFido2Credential.self, from: JSONSerialization.data(withJSONObject: json))
        let credential = try mapper.credential(from: imported, keys: keys)
        XCTAssertEqual(credential.credentialId, Data([1, 2, 3]))
        let exported = try mapper.encrypt(credential, keys: keys)
        XCTAssertEqual(try EncString(string: exported.credentialId!).decrypt(keys: keys), Data("b64.AQID".utf8))
        XCTAssertEqual(try EncString(string: exported.discoverable!).decrypt(keys: keys), Data("false".utf8))
    }

    func testNonDiscoverableRequiresAllowCredentials() throws {
        let keys = CryptoKeys(encryptionKey: Data(repeating: 4, count: 32), macKey: Data(repeating: 5, count: 32))
        let service = PasskeyAuthenticatorImpl()
        let registration = try service.makeCredential(rpId: "example.com", userHandle: Data([1]), userName: "u",
            userDisplayName: "U", clientDataHash: Data(repeating: 0, count: 32), excludeCredentials: [], existingCredentials: [])
        let mapper = PasskeyCredentialMapper()
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(mapper.encrypt(registration.credential, keys: keys))) as? [String: String])
        json["discoverable"] = try EncString.encrypt(data: Data("false".utf8), keys: keys).toString()
        let raw = try JSONDecoder().decode(RawFido2Credential.self, from: JSONSerialization.data(withJSONObject: json))
        let credential = try mapper.credential(from: raw, keys: keys)
        XCTAssertThrowsError(try service.getAssertion(rpId: "example.com", clientDataHash: Data(repeating: 0, count: 32),
            allowCredentials: [], credential: credential)) { XCTAssertEqual($0 as? PasskeyError, .credentialNotAllowed) }
        XCTAssertNoThrow(try service.getAssertion(rpId: "example.com", clientDataHash: Data(repeating: 0, count: 32),
            allowCredentials: [credential.credentialId], credential: credential))
    }

    func testRegistrationAndAssertionLayoutAndSignature() throws {
        let service = PasskeyAuthenticatorImpl(userVerified: true)
        let hash = Data(repeating: 7, count: 32)
        let registration = try service.makeCredential(rpId: "example.com", userHandle: Data([1, 2]),
            userName: "user", userDisplayName: "User", clientDataHash: hash, excludeCredentials: [], existingCredentials: [])
        let auth = registration.authenticatorData
        XCTAssertEqual(auth.prefix(32), Data(SHA256.hash(data: Data("example.com".utf8))))
        XCTAssertEqual(auth[32], 0x5d)
        XCTAssertEqual(auth[33..<37], Data(repeating: 0, count: 4))
        XCTAssertEqual(auth[37..<53], Data(repeating: 0, count: 16))
        XCTAssertEqual(auth[53..<55], Data([0, 16]))
        XCTAssertEqual(auth[55..<71], registration.credentialId)
        let credential = try XCTUnwrap(registration.credential as? CryptoKitPasskeyCredential)
        let publicKey = try credential.withPrivateKey { $0.publicKey }
        let xy = publicKey.x963Representation
        let expectedCOSE = Data([0xa5, 1, 2, 3, 0x26, 0x20, 1, 0x21, 0x58, 0x20])
            + xy[1..<33] + Data([0x22, 0x58, 0x20]) + xy[33..<65]
        XCTAssertEqual(auth.dropFirst(71), expectedCOSE)
        // Independent CBOR envelope: a3, fmt="none", attStmt={}, authData=bytes(148).
        let envelope = Data([0xa3, 0x63, 0x66, 0x6d, 0x74, 0x64, 0x6e, 0x6f, 0x6e, 0x65,
            0x67, 0x61, 0x74, 0x74, 0x53, 0x74, 0x6d, 0x74, 0xa0,
            0x68, 0x61, 0x75, 0x74, 0x68, 0x44, 0x61, 0x74, 0x61, 0x58, 0x94])
        XCTAssertEqual(registration.attestationObject, envelope + auth)
        let assertion = try service.getAssertion(rpId: "example.com", clientDataHash: hash,
            allowCredentials: [registration.credentialId], credential: registration.credential)
        XCTAssertEqual(assertion.authenticatorData, auth.prefix(32) + Data([0x1d, 0, 0, 0, 0]))
        XCTAssertEqual(assertion.userHandle, Data([1, 2]))
        XCTAssertEqual(assertion.counter, 0)
        XCTAssertTrue(publicKey.isValidSignature(try P256.Signing.ECDSASignature(derRepresentation: assertion.signature),
            for: assertion.authenticatorData + hash))
        XCTAssertThrowsError(try service.getAssertion(rpId: "evil.com", clientDataHash: hash,
            allowCredentials: [], credential: registration.credential))
        XCTAssertThrowsError(try service.getAssertion(rpId: "example.com", clientDataHash: hash,
            allowCredentials: [Data(repeating: 0, count: 16)], credential: registration.credential))
        XCTAssertThrowsError(try service.makeCredential(rpId: "example.com", userHandle: Data(), userName: "",
            userDisplayName: "", clientDataHash: Data(), excludeCredentials: [], existingCredentials: []))
    }

    func testEncryptedPKCS8RoundTripAndCounter() throws {
        let service = PasskeyAuthenticatorImpl()
        let registration = try service.makeCredential(rpId: "example.com", userHandle: Data([1]),
            userName: "user", userDisplayName: "User", clientDataHash: Data(repeating: 0, count: 32), excludeCredentials: [], existingCredentials: [])
        let keys = CryptoKeys(encryptionKey: Data(repeating: 4, count: 32), macKey: Data(repeating: 5, count: 32))
        let mapper = PasskeyCredentialMapper()
        let raw = try mapper.encrypt(registration.credential, keys: keys)
        XCTAssertTrue(raw.keyValue!.hasPrefix("2."))
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(raw)) as? [String: String])
        for (field, value) in json where field != "creationDate" {
            XCTAssertTrue(value.hasPrefix("2."), "Unencrypted field: \(field)")
        }
        let guid = String(decoding: try EncString(string: raw.credentialId!).decrypt(keys: keys), as: UTF8.self)
        XCTAssertEqual(guid.replacingOccurrences(of: "-", with: ""), registration.credentialId.map { String(format: "%02x", $0) }.joined())
        var corruptJSON = json
        corruptJSON["keyValue"] = "invalid-private-key"
        let corrupt = try JSONDecoder().decode(RawFido2Credential.self, from: JSONSerialization.data(withJSONObject: corruptJSON))
        let lazy = try mapper.credential(from: corrupt, keys: keys)
        XCTAssertThrowsError(try service.getAssertion(rpId: "example.com", clientDataHash: Data(repeating: 0, count: 32),
            allowCredentials: [], credential: lazy))
        let decoded = try mapper.credential(from: raw, keys: keys)
        XCTAssertEqual(decoded.credentialId, registration.credentialId)
        let original = try XCTUnwrap(registration.credential as? CryptoKitPasskeyCredential)
        let restored = try XCTUnwrap(decoded as? CryptoKitPasskeyCredential)
        XCTAssertEqual(try original.withPrivateKey { $0.derRepresentation }, try restored.withPrivateKey { $0.derRepresentation })
        let counted = try mapper.replacingCounter(in: raw, with: 41, keys: keys)
        let assertion = try service.getAssertion(rpId: "example.com", clientDataHash: Data(repeating: 0, count: 32),
            allowCredentials: [], credential: mapper.credential(from: counted, keys: keys))
        XCTAssertEqual(assertion.counter, 42)
        XCTAssertEqual(assertion.authenticatorData.suffix(4), Data([0, 0, 0, 42]))
        let wrongKeys = CryptoKeys(encryptionKey: Data(repeating: 9, count: 32), macKey: Data(repeating: 8, count: 32))
        XCTAssertThrowsError(try mapper.credential(from: raw, keys: wrongKeys))
    }
    func testExclusionsAndOverflow() throws {
        let service = PasskeyAuthenticatorImpl()
        let hash = Data(repeating: 1, count: 32)
        let registration = try service.makeCredential(rpId: "example.com", userHandle: Data([1]),
            userName: "u", userDisplayName: "U", clientDataHash: hash, excludeCredentials: [], existingCredentials: [])
        XCTAssertThrowsError(try service.makeCredential(rpId: "example.com", userHandle: Data([1]),
            userName: "u", userDisplayName: "U", clientDataHash: hash,
            excludeCredentials: [registration.credentialId], existingCredentials: [registration.credential])) {
                XCTAssertEqual($0 as? PasskeyError, .excludedCredential)
        }
        let overflow = CryptoKitPasskeyCredential(id: registration.credentialId, rpId: "example.com",
            userHandle: Data([1]), userName: "u", userDisplayName: "U", counter: .max, key: P256.Signing.PrivateKey())
        XCTAssertThrowsError(try service.getAssertion(rpId: "example.com", clientDataHash: hash,
            allowCredentials: [], credential: overflow)) { XCTAssertEqual($0 as? PasskeyError, .counterOverflow) }
    }

    func testEffectiveItemKeyAndPreservedContextThroughEdit() throws {
        let wireEncoder = JSONEncoder()
        wireEncoder.outputFormatting = .sortedKeys
        let vaultKeys = CryptoKeys(encryptionKey: Data(repeating: 1, count: 32), macKey: Data(repeating: 2, count: 32))
        let itemKeys = CryptoKeys(encryptionKey: Data(repeating: 3, count: 32), macKey: Data(repeating: 4, count: 32))
        let mapper = CipherMapper()
        let item = VaultItem(id: "test", name: "Login", isFavorite: false, isDeleted: false,
            creationDate: Date(), revisionDate: Date(), content: .login(LoginContent(username: "u",
            password: "p", uris: [], totp: nil, notes: nil, customFields: [])))
        let initial = try mapper.toRawCipher(DraftVaultItem(item), encryptedWith: itemKeys)
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(initial)) as? [String: Any])
        json["key"] = try EncString.encrypt(data: itemKeys.toData(), keys: vaultKeys).toString()
        let wrapped = try JSONDecoder().decode(RawCipher.self, from: JSONSerialization.data(withJSONObject: json))
        var content = try mapper.map(raw: wrapped, keys: vaultKeys).item.content
        let originalContext = try XCTUnwrap(content.updateContext)
        let registration = try PasskeyAuthenticatorImpl().makeCredential(rpId: "example.com", userHandle: Data([1]),
            userName: "u", userDisplayName: "U", clientDataHash: Data(repeating: 0, count: 32), excludeCredentials: [], existingCredentials: [])
        content.updateContext = try mapper.addingPasskey(registration.credential, to: originalContext, wrappingKeys: vaultKeys)
        let saved = try mapper.toRawCipher(DraftVaultItem(VaultItem(id: item.id, name: item.name,
            isFavorite: false, isDeleted: false, creationDate: item.creationDate, revisionDate: item.revisionDate,
            content: content)), encryptedWith: vaultKeys)
        var mixedJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(saved)) as? [String: Any])
        var loginJSON = try XCTUnwrap(mixedJSON["login"] as? [String: Any])
        var entries = try XCTUnwrap(loginJSON["fido2Credentials"] as? [[String: Any]])
        var malformed = entries[0]
        malformed["credentialId"] = try EncString.encrypt(data: Data("b64.CQkJ".utf8), keys: itemKeys).toString()
        malformed["counter"] = "corrupt"
        malformed["rpId"] = "corrupt"
        var unreadableID = malformed
        unreadableID["credentialId"] = "corrupt"
        entries = [malformed, entries[0], unreadableID]
        loginJSON["fido2Credentials"] = entries
        mixedJSON["login"] = loginJSON
        let mixed = try JSONDecoder().decode(RawCipher.self, from: JSONSerialization.data(withJSONObject: mixedJSON))
        content = try mapper.map(raw: mixed, keys: vaultKeys).item.content
        let context = try XCTUnwrap(content.updateContext)
        XCTAssertEqual(try mapper.passkeyCredentials(in: context, wrappingKeys: vaultKeys).count, 1)
        let stored = try XCTUnwrap(mapper.passkeyCredentials(in: context, wrappingKeys: vaultKeys).first)
        XCTAssertEqual(stored.credentialId, registration.credentialId)
        let updatedItem = VaultItem(id: item.id, name: item.name, isFavorite: false, isDeleted: false,
            creationDate: item.creationDate, revisionDate: item.revisionDate, content: content)
        var draft = DraftVaultItem(updatedItem)
        draft.name = "Edited"
        let edited = try mapper.toRawCipher(draft, encryptedWith: vaultKeys)
        XCTAssertEqual(edited.key, wrapped.key)
        let encrypted = try XCTUnwrap(edited.login?.fido2Credentials?[1])
        XCTAssertEqual(try wireEncoder.encode(edited.login?.fido2Credentials?[0]), try wireEncoder.encode(mixed.login?.fido2Credentials?[0]))
        XCTAssertEqual(try PasskeyCredentialMapper().credential(from: encrypted, keys: itemKeys).credentialId, registration.credentialId)
        let counterContext = try mapper.updatingPasskeyCounter(credentialId: stored.credentialId, counter: 0,
            in: context, wrappingKeys: vaultKeys)
        let counted = try XCTUnwrap(mapper.passkeyCredentials(in: counterContext, wrappingKeys: vaultKeys).first)
        XCTAssertEqual(counted.counter, 0)
        content.updateContext = counterContext
        let countedWire = try mapper.toRawCipher(DraftVaultItem(VaultItem(id: item.id, name: item.name,
            isFavorite: false, isDeleted: false, creationDate: item.creationDate, revisionDate: item.revisionDate,
            content: content)), encryptedWith: vaultKeys)
        for index in [0, 2] {
            XCTAssertEqual(try wireEncoder.encode(countedWire.login?.fido2Credentials?[index]),
                try wireEncoder.encode(mixed.login?.fido2Credentials?[index]))
        }
        let removed = try mapper.removingPasskey(credentialId: stored.credentialId, from: context, wrappingKeys: vaultKeys)
        content.updateContext = removed
        let removedWire = try mapper.toRawCipher(DraftVaultItem(VaultItem(id: item.id, name: item.name,
            isFavorite: false, isDeleted: false, creationDate: item.creationDate, revisionDate: item.revisionDate,
            content: content)), encryptedWith: vaultKeys)
        XCTAssertEqual(removedWire.login?.fido2Credentials?.count, 2)
        for (destination, source) in [(0, 0), (1, 2)] {
            XCTAssertEqual(try wireEncoder.encode(removedWire.login?.fido2Credentials?[destination]),
                           try wireEncoder.encode(mixed.login?.fido2Credentials?[source]))
        }
        XCTAssertThrowsError(try mapper.removingPasskey(credentialId: Data([99]), from: context, wrappingKeys: vaultKeys))
        XCTAssertThrowsError(try mapper.updatingPasskeyCounter(credentialId: stored.credentialId, counter: 2,
            in: context, wrappingKeys: vaultKeys))
        XCTAssertThrowsError(try mapper.addingPasskey(registration.credential, to: context, wrappingKeys: vaultKeys))
    }

}
