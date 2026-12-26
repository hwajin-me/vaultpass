import XCTest
import AuthenticationServices
import Darwin
@testable import VaultPass

@MainActor
final class PendingPasskeyChangeTests: XCTestCase {
    nonisolated struct Location: EncryptedVaultCacheLocation {
        let directory: URL
    }

    actor NetworkGate {
        private var released = false
        func release() { released = true }
        func wait() async throws {
            while !released { try await Task.sleep(for: .milliseconds(10)) }
        }
    }

    func testDrainDoesNotBlockExtensionAndPreservesNewRecords() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let queue = PendingPasskeyChangeQueue(location: Location(directory: directory))
        let other = PendingPasskeyChangeQueue(location: Location(directory: directory))
        let keys = CryptoKeys(encryptionKey: Data(repeating: 1, count: 32), macKey: Data(repeating: 2, count: 32))
        let name = try EncString.encrypt(data: Data("name".utf8), keys: keys).toString()
        let raw = try JSONDecoder().decode(RawCipher.self, from: JSONSerialization.data(withJSONObject:
            ["id": "local", "type": 1, "name": name, "favorite": false, "login": [:]]))
        try await queue.enqueue(cipher: raw, credentialID: Data([1]), kind: .passkeyAdded, expectedGeneration: Data(), accountID: "test-account")
        let api = MockVaultPassAPIClient()
        let entered = expectation(description: "Fake API entered")
        let gate = NetworkGate()
        api.syncHook = {
            entered.fulfill()
            try await gate.wait()
        }
        let consumer = PendingPasskeyChangeConsumer(queue: queue)
        let task = Task { try await consumer.drain(api: api, keys: keys, orgKeys: [:], accountID: "test-account", validateSession: {}) }
        await fulfillment(of: [entered], timeout: 3)
        let second = try await PendingPasskeyChangeConsumer(queue: other).drain(api: api, keys: keys, orgKeys: [:], accountID: "test-account", validateSession: {})
        XCTAssertTrue(second.retryPending)
        let start = ContinuousClock.now
        let snapshot = try await other.records()
        XCTAssertEqual(snapshot.count, 1)
        try await other.enqueue(cipher: raw, credentialID: Data([2]), kind: .passkeyAdded, expectedGeneration: Data(), accountID: "test-account")
        XCTAssertLessThan(start.duration(to: .now), .seconds(1))
        await gate.release()
        _ = try await task.value
        let remaining = try await other.records()
        XCTAssertEqual(remaining.count, 2)
        XCTAssertTrue(remaining.contains { $0.credentialID == Data([2]) })
    }

    func testDrainReusesSnapshotForMissingCiphers() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let queue = PendingPasskeyChangeQueue(location: Location(directory: directory))
        let keys = CryptoKeys(encryptionKey: Data(repeating: 1, count: 32), macKey: Data(repeating: 2, count: 32))
        let name = try EncString.encrypt(data: Data("name".utf8), keys: keys).toString()
        for id in ["one", "two"] {
            let raw = try JSONDecoder().decode(RawCipher.self, from: JSONSerialization.data(withJSONObject:
                ["id": id, "type": 1, "name": name, "favorite": false, "login": [:]]))
            try await queue.enqueue(cipher: raw, credentialID: Data(id.utf8), kind: .passkeyAdded,
                expectedGeneration: Data(), accountID: "test-account")
        }
        let calls = MockLockedValue<Int>(0)
        let api = MockVaultPassAPIClient()
        api.syncHook = { calls.value += 1 }
        let result = try await PendingPasskeyChangeConsumer(queue: queue).drain(api: api, keys: keys,
            orgKeys: [:], accountID: "test-account", validateSession: {})
        XCTAssertEqual(result.issues.count, 2)
        XCTAssertEqual(calls.value, 1)
    }

    func testStoreContentionWaitsWithinBoundAndTimesOutBeyondBound() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let queue = PendingPasskeyChangeQueue(location: Location(directory: directory))
        _ = try await queue.records()
        let fd = open(directory.appendingPathComponent("PendingPasskeys/store.lock").path, O_RDWR)
        XCTAssertGreaterThanOrEqual(fd, 0)
        defer { close(fd) }
        XCTAssertEqual(flock(fd, LOCK_EX | LOCK_NB), 0)
        let reader = Task { try await queue.records() }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(flock(fd, LOCK_UN), 0)
        _ = try await reader.value
        XCTAssertEqual(flock(fd, LOCK_EX | LOCK_NB), 0)
        let start = ContinuousClock.now
        do {
            _ = try await queue.records()
            XCTFail("Expected bounded lock timeout")
        } catch {
            XCTAssertEqual((error as NSError).code, CocoaError.fileLocking.rawValue)
        }
        XCTAssertLessThan(start.duration(to: .now), .seconds(2))
    }

    func testMalformedRecordIsQuarantinedAndReported() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let folder = directory.appendingPathComponent("PendingPasskeys")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("broken".utf8).write(to: folder.appendingPathComponent("broken.json"))
        let queue = PendingPasskeyChangeQueue(location: Location(directory: directory))
        let records = try await queue.records()
        XCTAssertTrue(records.isEmpty)
        let issues = try await queue.failedIssues()
        XCTAssertEqual(issues.count, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.appendingPathComponent("Quarantine/broken.json").path))
        let again = try await queue.failedIssues()
        XCTAssertEqual(again.map(\.id), issues.map(\.id), "a new ID at every sync could never be discarded")
        try await queue.discard(try XCTUnwrap(issues.first).id)
        let discarded = try await queue.failedIssues()
        XCTAssertTrue(discarded.isEmpty)
    }

    func testAuthenticatorFlagsRequireCurrentVerification() {
        XCTAssertEqual(PasskeyAuthenticatorImpl.flags(registration: false, verified: false), 0x19)
        XCTAssertEqual(PasskeyAuthenticatorImpl.flags(registration: false, verified: true), 0x1d)
        XCTAssertEqual(PasskeyAuthenticatorImpl.flags(registration: true, verified: false), 0x59)
        XCTAssertEqual(PasskeyAuthenticatorImpl.flags(registration: true, verified: true), 0x5d)
    }

    func testDrainDropsLegacyAndOtherAccountAndCleansSideFiles() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let queue = PendingPasskeyChangeQueue(location: Location(directory: directory))
        let keys = CryptoKeys(encryptionKey: Data(repeating: 1, count: 32), macKey: Data(repeating: 2, count: 32))
        let name = try EncString.encrypt(data: Data("name".utf8), keys: keys).toString()
        let raw = try JSONDecoder().decode(RawCipher.self, from: JSONSerialization.data(withJSONObject:
            ["id": "local", "type": 1, "name": name, "favorite": false, "login": [:]]))
        for (account, kind) in [(nil, .passkeyAdded), ("other", .counterUpdated)] as [(String?, PendingPasskeyChange.Kind)] {
            try await queue.enqueue(cipher: raw, credentialID: Data([1]), kind: kind, expectedGeneration: Data(), accountID: account)
        }
        let records = try await queue.records()
        for record in records { try await queue.recordCreateAttempt(record.id) }
        try await queue.recordCreatedCipherID("server", for: "local")
        let token = Data(("local:" + Data([1]).base64EncodedString()).utf8).base64EncodedString().replacingOccurrences(of: "/", with: "_")
        try Data().write(to: directory.appendingPathComponent("PendingPasskeys/" + token + ".counter"))
        let result = try await PendingPasskeyChangeConsumer(queue: queue).drain(api: MockVaultPassAPIClient(), keys: keys, orgKeys: [:], accountID: "current", validateSession: {})
        XCTAssertEqual(result.drainedCount, 0)
        let remaining = try await queue.records()
        XCTAssertTrue(remaining.isEmpty)
        let files = try FileManager.default.contentsOfDirectory(atPath: directory.appendingPathComponent("PendingPasskeys").path)
        XCTAssertFalse(files.contains { ["counter", "attempt", "receipt"].contains(URL(fileURLWithPath: $0).pathExtension) })
    }

    func testExpiredPublicationNeverEnqueues() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let queue = PendingPasskeyChangeQueue(location: Location(directory: directory))
        let keys = CryptoKeys(encryptionKey: Data(repeating: 1, count: 32), macKey: Data(repeating: 2, count: 32))
        let name = try EncString.encrypt(data: Data("name".utf8), keys: keys).toString()
        let raw = try JSONDecoder().decode(RawCipher.self, from: JSONSerialization.data(withJSONObject:
            ["id": "local", "type": 1, "name": name, "favorite": false, "login": [:]]))
        do {
            try await queue.enqueue(cipher: raw, credentialID: Data([1]), kind: .passkeyAdded,
                                    expectedGeneration: Data(), accountID: "current", validatePublish: { throw CancellationError() })
            XCTFail("Expired request published")
        } catch is CancellationError {}
        let records = try await queue.records()
        XCTAssertTrue(records.isEmpty)
        let directoryMode = try FileManager.default.attributesOfItem(atPath: directory.appendingPathComponent("PendingPasskeys").path)[.posixPermissions] as? NSNumber
        XCTAssertEqual(directoryMode?.intValue, 0o700)
    }

    func testDeletedCipherRetainsPendingUpdate() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let queue = PendingPasskeyChangeQueue(location: Location(directory: directory))
        let keys = CryptoKeys(encryptionKey: Data(repeating: 1, count: 32), macKey: Data(repeating: 2, count: 32))
        let name = try EncString.encrypt(data: Data("name".utf8), keys: keys).toString()
        let raw = try JSONDecoder().decode(RawCipher.self, from: JSONSerialization.data(withJSONObject:
            ["id": "missing", "type": 1, "name": name, "favorite": false, "login": [:]]))
        try await queue.enqueue(cipher: raw, credentialID: Data([1]), kind: .counterUpdated, expectedGeneration: Data(), accountID: "test-account")
        let api = MockVaultPassAPIClient()
        api.syncShouldThrow = APIError.httpError(statusCode: 404, body: "")
        let result = try await PendingPasskeyChangeConsumer(queue: queue).drain(api: api, keys: keys, orgKeys: [:], accountID: "test-account", validateSession: {})
        XCTAssertEqual(result.issues.count, 1)
        XCTAssertEqual(result.drainedCount, 0)
        let failed = try await queue.failedIssues()
        XCTAssertEqual(failed.count, 1)
        try await queue.discard(failed[0].id)
        let records = try await queue.records()
        XCTAssertEqual(records.count, 0)
    }

    func testQuarantineContinuesOtherCredentialsAndBlocksDependentsAcrossDrains() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let queue = PendingPasskeyChangeQueue(location: Location(directory: directory))
        let keys = CryptoKeys(encryptionKey: Data(repeating: 1, count: 32), macKey: Data(repeating: 2, count: 32))
        let name = try EncString.encrypt(data: Data("name".utf8), keys: keys).toString()
        func cipher(_ id: String) throws -> RawCipher {
            try JSONDecoder().decode(RawCipher.self, from: JSONSerialization.data(withJSONObject:
                ["id": id, "type": 1, "name": name, "favorite": false, "login": [:]]))
        }
        // Invalid operation quarantines the first record before any network write.
        try await queue.enqueue(cipher: cipher("bad"), credentialID: Data([1]), kind: .counterUpdated, expectedGeneration: Data(), isNewCipher: true, accountID: "test-account")
        try await queue.enqueue(cipher: cipher("bad"), credentialID: Data([2]), kind: .passkeyAdded, expectedGeneration: Data(), isNewCipher: true, accountID: "test-account")
        try await queue.enqueue(cipher: cipher("dependent"), credentialID: Data([1]), kind: .passkeyAdded, expectedGeneration: Data(), isNewCipher: true, accountID: "test-account")
        try await queue.enqueue(cipher: cipher("good"), credentialID: Data([3]), kind: .passkeyAdded, expectedGeneration: Data(), isNewCipher: true, accountID: "test-account")
        let api = MockVaultPassAPIClient()
        api.createCipherResponse = try cipher("server")
        let consumer = PendingPasskeyChangeConsumer(queue: queue)
        let result = try await consumer.drain(api: api, keys: keys, orgKeys: [:], accountID: "test-account", validateSession: {})
        XCTAssertEqual(result.drainedCount, 1)
        XCTAssertEqual(result.issues.count, 1)
        XCTAssertEqual(api.createCipherCallCount, 1)
        let second = try await consumer.drain(api: api, keys: keys, orgKeys: [:], accountID: "test-account", validateSession: {})
        XCTAssertEqual(second.drainedCount, 0)
        XCTAssertEqual(api.createCipherCallCount, 1)
        let retained = try await queue.records()
        XCTAssertEqual(retained.count, 3)
    }

    func testNewCipherPostsAndRecordsServerID() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let queue = PendingPasskeyChangeQueue(location: Location(directory: directory))
        let keys = CryptoKeys(encryptionKey: Data(repeating: 1, count: 32), macKey: Data(repeating: 2, count: 32))
        let name = try EncString.encrypt(data: Data("name".utf8), keys: keys).toString()
        func cipher(_ id: String) throws -> RawCipher {
            try JSONDecoder().decode(RawCipher.self, from: JSONSerialization.data(withJSONObject:
                ["id": id, "type": 1, "name": name, "favorite": false, "login": [:]]))
        }
        try await queue.enqueue(cipher: cipher("local"), credentialID: Data([1]), kind: .passkeyAdded, expectedGeneration: Data(), isNewCipher: true, accountID: "test-account")
        let api = MockVaultPassAPIClient()
        api.createCipherResponse = try cipher("server")
        let count = try await PendingPasskeyChangeConsumer(queue: queue).drain(api: api, keys: keys, orgKeys: [:], accountID: "test-account", validateSession: {})
        XCTAssertEqual(count.drainedCount, 1)
        XCTAssertEqual(api.createCipherCallCount, 1)
        let serverID = try await queue.createdCipherID(for: "local")
        XCTAssertNil(serverID)
        let records = try await queue.records()
        XCTAssertTrue(records.isEmpty)
    }

    func testQueueRejectsPlaintextAndRevokedWrites() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let location = Location(directory: directory)
        let queue = PendingPasskeyChangeQueue(location: location)
        let cache = EncryptedVaultCache(location: location)
        let generation = try await cache.revocationGeneration()
        let raw = try JSONDecoder().decode(RawCipher.self, from: Data(#"{"id":"cipher","type":1,"name":"plaintext-secret","favorite":false,"login":{}}"#.utf8))
        do {
            try await queue.enqueue(cipher: raw, credentialID: Data([1]), kind: .passkeyAdded, expectedGeneration: generation)
            XCTFail("plaintext accepted")
        } catch {}
        try await cache.revokeCredentials()
        do {
            try await queue.enqueue(cipher: raw, credentialID: Data([1]), kind: .passkeyAdded, expectedGeneration: generation)
            XCTFail("revoked write accepted")
        } catch {}
        let records = try await queue.records()
        XCTAssertTrue(records.isEmpty)
    }

    func testQueuePersistsCiphertextInOrderAndAcknowledgesIdempotently() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let queue = PendingPasskeyChangeQueue(location: Location(directory: directory))
        let keys = CryptoKeys(encryptionKey: Data(repeating: 1, count: 32), macKey: Data(repeating: 2, count: 32))
        let name = try EncString.encrypt(data: Data("private-name".utf8), keys: keys).toString()
        let payload: [String: Any] = ["id": "cipher", "type": 1, "name": name, "favorite": false, "login": [:]]
        let raw = try JSONDecoder().decode(RawCipher.self, from: JSONSerialization.data(withJSONObject: payload))
        try await queue.enqueue(cipher: raw, credentialID: Data([1]), kind: .passkeyAdded, expectedGeneration: Data(), accountID: "test-account")
        try await queue.enqueue(cipher: raw, credentialID: Data([1]), kind: .counterUpdated, expectedGeneration: Data(), accountID: "test-account")
        let records = try await queue.records()
        XCTAssertEqual(records.map(\.kind), [.passkeyAdded, .counterUpdated])
        for record in records {
            let bytes = try Data(contentsOf: directory.appendingPathComponent("PendingPasskeys/\(record.id.uuidString).json"))
            XCTAssertFalse(String(decoding: bytes, as: UTF8.self).contains("private-name"))
            let mode = try FileManager.default.attributesOfItem(atPath: directory.appendingPathComponent("PendingPasskeys/\(record.id.uuidString).json").path)[.posixPermissions] as? NSNumber
            XCTAssertEqual(mode?.intValue, 0o600)
            try await queue.acknowledge(record.id)
            try await queue.acknowledge(record.id)
        }
        let remaining = try await queue.records()
        XCTAssertTrue(remaining.isEmpty)
    }
    func testConflictReapplyPreservesServerFieldsAndRetryIsIdempotent() throws {
        let keys = CryptoKeys(encryptionKey: Data(repeating: 1, count: 32), macKey: Data(repeating: 2, count: 32))
        let registration = try PasskeyAuthenticatorImpl().makeCredential(rpId: "example.com", userHandle: Data([1]),
            userName: "private-user", userDisplayName: "Private", clientDataHash: Data(repeating: 0, count: 32),
            excludeCredentials: [], existingCredentials: [])
        let passkey = try PasskeyCredentialMapper().encrypt(registration.credential, keys: keys)
        func cipher(name: String, credentials: [RawFido2Credential], revision: String) throws -> RawCipher {
            let encryptedName = try EncString.encrypt(data: Data(name.utf8), keys: keys).toString()
            let login: [String: Any] = ["fido2Credentials": try JSONSerialization.jsonObject(with: JSONEncoder().encode(credentials))]
            let json: [String: Any] = ["id": "cipher", "type": 1, "name": encryptedName, "favorite": false,
                                      "login": login, "revisionDate": revision]
            return try JSONDecoder().decode(RawCipher.self, from: JSONSerialization.data(withJSONObject: json))
        }
        let target = try cipher(name: "old", credentials: [passkey], revision: "2026-01-01T00:00:00Z")
        let fresh = try cipher(name: "server-edited", credentials: [], revision: "2026-02-01T00:00:00Z")
        let record = PendingPasskeyChange(id: UUID(), cipherId: "cipher", revisionDate: target.revisionDate,
            encryptedCipher: try JSONEncoder().encode(target), credentialID: registration.credentialId,
            kind: .passkeyAdded, createdAt: Date(), revocationGeneration: Data())
        let merged = try XCTUnwrap(CipherMapper().reapplyingPendingPasskey(record, target: target, fresh: fresh, keys: keys))
        XCTAssertEqual(merged.name, fresh.name)
        XCTAssertEqual(merged.revisionDate, fresh.revisionDate)
        XCTAssertEqual(merged.login?.fido2Credentials?.count, 1)
        XCTAssertNil(try CipherMapper().reapplyingPendingPasskey(record, target: target, fresh: merged, keys: keys))
    }

    func testConsumerQuarantines4xxAndRetainsNetworkFailure() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let queue = PendingPasskeyChangeQueue(location: Location(directory: directory))
        let keys = CryptoKeys(encryptionKey: Data(repeating: 1, count: 32), macKey: Data(repeating: 2, count: 32))
        let name = try EncString.encrypt(data: Data("private".utf8), keys: keys).toString()
        let json: [String: Any] = ["id": "cipher", "type": 1, "name": name, "favorite": false, "login": [:]]
        let raw = try JSONDecoder().decode(RawCipher.self, from: JSONSerialization.data(withJSONObject: json))
        let api = MockVaultPassAPIClient()
        let consumer = PendingPasskeyChangeConsumer(queue: queue)
        try await queue.enqueue(cipher: raw, credentialID: Data([1]), kind: .passkeyAdded, expectedGeneration: Data(), accountID: "test-account")
        api.syncShouldThrow = URLError(.notConnectedToInternet)
        let deferred = try await consumer.drain(api: api, keys: keys, orgKeys: [:], accountID: "test-account", validateSession: {})
        XCTAssertTrue(deferred.retryPending)
        let retained = try await queue.records()
        XCTAssertEqual(retained.count, 1)
        api.syncShouldThrow = APIError.httpError(statusCode: 403, body: "private-server-body")
        let rejected = try await consumer.drain(api: api, keys: keys, orgKeys: [:], accountID: "test-account", validateSession: {})
        XCTAssertEqual(rejected.issues.count, 1)
        let remaining = try await queue.records()
        XCTAssertEqual(remaining.count, 1)
        XCTAssertEqual(remaining.first?.failureReason, "rejected")
    }

    /// The API client reports a stale revision as `VaultError.revisionConflict`; the drain must read
    /// the item again instead of putting every later record off.
    func testRevisionConflictReadsTheItemAgain() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let queue = PendingPasskeyChangeQueue(location: Location(directory: directory))
        let keys = CryptoKeys(encryptionKey: Data(repeating: 1, count: 32), macKey: Data(repeating: 2, count: 32))
        let name = try EncString.encrypt(data: Data("name".utf8), keys: keys).toString()
        let made = try PasskeyAuthenticatorImpl().makeCredential(rpId: "example.com", userHandle: Data([1]), userName: "u",
            userDisplayName: "U", clientDataHash: Data(repeating: 0, count: 32), excludeCredentials: [], existingCredentials: [])
        let passkey = try JSONSerialization.jsonObject(with: JSONEncoder().encode(PasskeyCredentialMapper().encrypt(made.credential, keys: keys)))
        func cipher(_ login: [String: Any]) throws -> RawCipher {
            try JSONDecoder().decode(RawCipher.self, from: JSONSerialization.data(withJSONObject:
                ["id": "cipher", "type": 1, "name": name, "favorite": false, "login": login]))
        }
        try await queue.enqueue(cipher: try cipher(["fido2Credentials": [passkey]]), credentialID: made.credentialId,
                                kind: .passkeyAdded, expectedGeneration: Data(), accountID: "test-account")
        let reads = MockLockedValue<Int>(0)
        let api = MockVaultPassAPIClient()
        api.syncHook = { reads.value += 1 }
        api.updateCipherShouldThrow = VaultError.revisionConflict
        _ = try await PendingPasskeyChangeConsumer(queue: queue).drain(api: api, keys: keys, orgKeys: [:],
            accountID: "test-account", initialCiphers: [try cipher([:])], validateSession: {})
        XCTAssertEqual(reads.value, 1)
    }

    /// The site already stored the public key: deleting the only private key locks the user out.
    func testPasskeySurvivesLockAndForeignSyncUntilOwnerSignsOut() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = EncryptedVaultCache(location: Location(directory: directory))
        let queue = await cache.pendingPasskeyQueue()
        let keys = CryptoKeys(encryptionKey: Data(repeating: 1, count: 32), macKey: Data(repeating: 2, count: 32))
        let name = try EncString.encrypt(data: Data("name".utf8), keys: keys).toString()
        let raw = try JSONDecoder().decode(RawCipher.self, from: JSONSerialization.data(withJSONObject:
            ["id": "local", "type": 1, "name": name, "favorite": false, "login": [:]]))
        try await queue.enqueue(cipher: raw, credentialID: Data([1]), kind: .passkeyAdded,
                                expectedGeneration: Data(), isNewCipher: true, accountID: "owner")
        let first = try await queue.records()
        try await queue.recordCreateAttempt(try XCTUnwrap(first.first).id)

        try await cache.revokeCredentials()
        let locked = try await queue.records()
        XCTAssertEqual(locked.map(\.id), first.map(\.id), "a lock deleted the passkey")
        let attempt = try await queue.createAttemptState(first[0].id)
        XCTAssertEqual(attempt, 0, "the retry evidence must stay, or the passkey is created twice")

        let api = MockVaultPassAPIClient()
        let foreign = try await PendingPasskeyChangeConsumer(queue: queue)
            .drain(api: api, keys: keys, orgKeys: [:], accountID: "other", validateSession: {})
        XCTAssertEqual(foreign.drainedCount, 0)
        XCTAssertTrue(foreign.issues.isEmpty)
        XCTAssertEqual(api.createCipherCallCount, 0)
        try await cache.revokeCredentials(removingAccount: "other")
        let kept = try await queue.records()
        XCTAssertEqual(kept.count, 1)

        try await cache.revokeCredentials(removingAccount: "owner")
        let removed = try await queue.records()
        XCTAssertTrue(removed.isEmpty)
    }

    func testPasswordSurvivesLockAndForeignSyncUntilOwnerSignsOut() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = EncryptedVaultCache(location: Location(directory: directory))
        let queue = await cache.pendingPasskeyQueue()
        let keys = CryptoKeys(encryptionKey: Data(repeating: 1, count: 32), macKey: Data(repeating: 2, count: 32))
        let draft = try AutoFillPasswordDraft.make(
            service: ASCredentialServiceIdentifier(identifier: "example.com", type: .domain),
            credential: ASPasswordCredential(user: "fixture", password: "test-password"))
        let cipher = try CipherMapper().toRawCipher(draft, encryptedWith: keys)
        try await queue.enqueue(cipher: cipher, credentialID: Data(cipher.id.utf8), kind: .passwordAdded,
                                expectedGeneration: Data(), isNewCipher: true, accountID: "owner")
        let jobs = try await queue.records()
        let job = try XCTUnwrap(jobs.first)
        let api = MockVaultPassAPIClient()
        let consumer = PendingPasskeyChangeConsumer(queue: queue)
        api.createCipherShouldThrow = URLError(.notConnectedToInternet)
        let offline = try await consumer.drain(api: api, keys: keys, orgKeys: [:], accountID: "owner", validateSession: {})
        XCTAssertTrue(offline.retryPending)
        let attempt = try await queue.createAttemptState(job.id)
        XCTAssertNil(attempt)
        try await queue.recordCreateAttempt(job.id)
        try await cache.revokeCredentials()
        let stale = try await queue.acknowledge(job)
        XCTAssertFalse(stale)
        let foreign = try await consumer.drain(api: api, keys: keys, orgKeys: [:], accountID: "other", validateSession: {})
        XCTAssertEqual(foreign.drainedCount, 0)
        let retained = try await queue.createAttemptState(job.id)
        XCTAssertEqual(retained, 0)
        let unresolved = try await consumer.drain(api: api, keys: keys, orgKeys: [:], accountID: "owner", validateSession: {})
        XCTAssertEqual(unresolved.issues.first?.reason, PendingPasskeyIssue.unconfirmedPassword)
        try await cache.wipe(accountID: "other")
        let hidden = try await queue.failedIssues(accountID: "other")
        XCTAssertTrue(hidden.isEmpty)
        try await queue.retryPassword(job.id, accountID: "owner")
        let ready = try await queue.records()
        XCTAssertEqual(ready.first?.id, job.id)
        XCTAssertNil(ready.first?.failureReason)
        let cleared = try await queue.createAttemptState(job.id)
        XCTAssertNil(cleared)
        try await cache.wipe(accountID: "owner")
        let remaining = try await queue.records()
        XCTAssertTrue(remaining.isEmpty)
    }

    func testPasswordSaveRequiresSessionAndReconcilesLostCreateWithoutUpdating() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = EncryptedVaultCache(location: Location(directory: directory))
        let queue = await cache.pendingPasskeyQueue()
        let keys = CryptoKeys(encryptionKey: Data(repeating: 1, count: 32), macKey: Data(repeating: 2, count: 32))
        let keychain = MockKeychainService()
        let biometric = MockBiometricKeychainService()
        keychain.seed(key: KeychainKey.activeUserId, value: "account")
        try biometric.writeBiometric(data: keys.toData(), key: KeychainKey.biometricVaultKey("account"))
        let payload = try JSONSerialization.data(withJSONObject: [
            "profile": ["id": "account", "email": "user@example.com", "key": "unused"],
            "ciphers": [] as [String]
        ])
        try await cache.write(.init(accountID: "account", revisionDate: Date(), payload: payload))
        let vault = OfflineCredentialVault(keychain: keychain, biometric: biometric, cache: cache)
        let draft = try AutoFillPasswordDraft.make(
            service: ASCredentialServiceIdentifier(identifier: "example.com", type: .domain),
            credential: ASPasswordCredential(user: "test-user", password: "test-password"))
        do {
            try await vault.savePassword(draft)
            XCTFail("Locked save succeeded")
        } catch OfflineCredentialError.unavailable {}
        _ = try await vault.unlockWithBiometrics(scope: .all)
        try await vault.savePassword(draft)
        let records = try await queue.records()
        XCTAssertEqual(records.count, 1)
        let record = try XCTUnwrap(records.first)
        XCTAssertEqual(record.kind, .passwordAdded)
        XCTAssertTrue(record.filename.hasSuffix(".password"))
        XCTAssertEqual(record.isNewCipher, true)
        XCTAssertEqual(record.accountID, "account")
        XCTAssertNotEqual(record.cipherId, draft.id)
        let encoded = String(decoding: record.encryptedCipher, as: UTF8.self)
        for value in ["test-user", "test-password", "example.com"] {
            XCTAssertFalse(encoded.contains(value))
        }
        let target = try JSONDecoder().decode(RawCipher.self, from: record.encryptedCipher)
        let independent = try CipherMapper().toRawCipher(draft, encryptedWith: keys)
        XCTAssertFalse(PendingPasskeyChange.matchesPassword(target, independent))
        do {
            try await queue.enqueue(cipher: target, credentialID: record.credentialID, kind: .passwordAdded,
                                    expectedGeneration: Data(), isNewCipher: false, accountID: "account")
            XCTFail("Password update entered the create-only queue")
        } catch PendingPasskeyChangeError.invalidPayload {}
        let password = try XCTUnwrap(target.login?.password)
        XCTAssertEqual(try EncString(string: password).decrypt(keys: keys), Data("test-password".utf8))
        let api = MockVaultPassAPIClient()
        let consumer = PendingPasskeyChangeConsumer(queue: queue)
        api.createCipherShouldThrow = URLError(.timedOut)
        let first = try await consumer.drain(api: api, keys: keys, orgKeys: [:], accountID: "account", validateSession: {})
        XCTAssertTrue(first.retryPending)
        var server = try XCTUnwrap(JSONSerialization.jsonObject(with: record.encryptedCipher) as? [String: Any])
        server["id"] = "server"
        let created = try JSONDecoder().decode(RawCipher.self, from: JSONSerialization.data(withJSONObject: server))
        let base = try await api.fetchSync()
        api.syncResponse = SyncResponse(profile: base.profile, ciphers: [created], folders: [])
        api.createCipherShouldThrow = nil
        let retry = try await consumer.drain(api: api, keys: keys, orgKeys: [:], accountID: "account", validateSession: {})
        XCTAssertEqual(retry.drainedCount, 1)

        // A crash between receipt persistence and acknowledgement must never lead to a PUT.
        try await vault.savePassword(draft)
        let next = try await queue.records()
        let second = try XCTUnwrap(next.first)
        XCTAssertNotEqual(second.cipherId, record.cipherId)
        try await queue.recordCreatedCipherID("server", for: second.cipherId)
        let recovered = try await consumer.drain(api: api, keys: keys, orgKeys: [:], accountID: "account", validateSession: {})
        XCTAssertEqual(recovered.drainedCount, 1)
        XCTAssertEqual(api.createCipherCallCount, 1)
        XCTAssertEqual(api.updateCipherCallCount, 0)

        // An unrelated or re-encrypted server login cannot prove a POST failed.
        try await vault.savePassword(draft)
        let pending = try await queue.records()
        let uncertain = try XCTUnwrap(pending.first)
        try await queue.recordCreateAttempt(uncertain.id)
        let unresolved = try await consumer.drain(api: api, keys: keys, orgKeys: [:], accountID: "account", validateSession: {})
        XCTAssertEqual(unresolved.issues.first?.id, uncertain.id)
        XCTAssertEqual(api.createCipherCallCount, 1)
        do {
            try await queue.discard(uncertain.id, accountID: "other")
            XCTFail("A different account discarded the pending login")
        } catch PendingPasskeyChangeError.revoked {}
        try await queue.discard(uncertain.id, accountID: "account")
        let afterDiscard = try await queue.records()
        XCTAssertTrue(afterDiscard.isEmpty)
        try await cache.revokeCredentials()
        do {
            try await vault.savePassword(draft)
            XCTFail("Revoked save succeeded")
        } catch OfflineCredentialError.sessionExpired {}
        let remaining = try await queue.records()
        XCTAssertTrue(remaining.isEmpty)
    }

    func testLostCreateResponseReconcilesBeforeRetryAndRetains4xx() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let queue = PendingPasskeyChangeQueue(location: Location(directory: directory))
        let keys = CryptoKeys(encryptionKey: Data(repeating: 1, count: 32), macKey: Data(repeating: 2, count: 32))
        let name = try EncString.encrypt(data: Data("name".utf8), keys: keys).toString()
        let id = Data([1, 2, 3])
        let encryptedID = try EncString.encrypt(data: Data("b64.AQID".utf8), keys: keys).toString()
        func cipher(_ id: String) throws -> RawCipher {
            try JSONDecoder().decode(RawCipher.self, from: JSONSerialization.data(withJSONObject:
                ["id": id, "type": 1, "name": name, "favorite": false,
                 "login": ["fido2Credentials": [["credentialId": encryptedID]]]]))
        }
        let api = MockVaultPassAPIClient()
        let consumer = PendingPasskeyChangeConsumer(queue: queue)
        try await queue.enqueue(cipher: cipher("local"), credentialID: id, kind: .passkeyAdded, expectedGeneration: Data(), isNewCipher: true, accountID: "test-account")
        api.createCipherShouldThrow = URLError(.timedOut)
        let transient = try await consumer.drain(api: api, keys: keys, orgKeys: [:], accountID: "test-account", validateSession: {})
        XCTAssertTrue(transient.retryPending)
        let base = try await api.fetchSync()
        let sync = SyncResponse(profile: base.profile, ciphers: [try cipher("server")], folders: [])
        api.syncResponse = sync
        api.createCipherShouldThrow = nil
        _ = try await consumer.drain(api: api, keys: keys, orgKeys: [:], accountID: "test-account", validateSession: {})
        XCTAssertEqual(api.createCipherCallCount, 1)
        let receipt = try await queue.createdCipherID(for: "local")
        XCTAssertNil(receipt)
        try await queue.enqueue(cipher: cipher("rejected"), credentialID: id, kind: .passkeyAdded, expectedGeneration: Data(), isNewCipher: true, accountID: "test-account")
        api.createCipherShouldThrow = APIError.httpError(statusCode: 403, body: "")
        for _ in 0..<2 {
            let rejected = try await consumer.drain(api: api, keys: keys, orgKeys: [:], accountID: "test-account", validateSession: {})
            XCTAssertEqual(rejected.issues.count, 1)
        }
        XCTAssertEqual(api.createCipherCallCount, 2)
        let records = try await queue.records()
        XCTAssertEqual(records.count, 1)
    }

    func testAcknowledgementRemovesCounterSnapshot() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let first = PendingPasskeyChangeQueue(location: Location(directory: directory))
        let second = PendingPasskeyChangeQueue(location: Location(directory: directory))
        let keys = CryptoKeys(encryptionKey: Data(repeating: 1, count: 32), macKey: Data(repeating: 2, count: 32))
        let made = try PasskeyAuthenticatorImpl().makeCredential(rpId: "example.com", userHandle: Data([1]), userName: "u", userDisplayName: "U", clientDataHash: Data(repeating: 0, count: 32), excludeCredentials: [], existingCredentials: [])
        let rawKey = try PasskeyCredentialMapper().encrypt(made.credential, keys: keys)
        for (queue, counter) in [(first, UInt32(9)), (second, UInt32(3)), (first, UInt32(7))] {
            let credential = try PasskeyCredentialMapper().replacingCounter(in: rawKey, with: counter, keys: keys)
            let raw = try JSONDecoder().decode(RawCipher.self, from: JSONSerialization.data(withJSONObject:
                ["id": "cipher", "type": 1, "name": try EncString.encrypt(data: Data("n".utf8), keys: keys).toString(), "favorite": false, "login": ["fido2Credentials": try JSONSerialization.jsonObject(with: JSONEncoder().encode([credential]))]]))
            try await queue.enqueue(cipher: raw, credentialID: made.credentialId, kind: .counterUpdated, expectedGeneration: Data(), wrappingKeys: keys, accountID: "test-account")
            // Acknowledgement removes side files so stale snapshots cannot override new input.
            if counter != 7 {
                for record in try await queue.records() { try await queue.acknowledge(record.id) }
            }
        }
        let records = try await first.records()
        let latest = try JSONDecoder().decode(RawCipher.self, from: XCTUnwrap(records.last).encryptedCipher)
        let credential = try PasskeyCredentialMapper().credential(from: XCTUnwrap(latest.login?.fido2Credentials?.first), keys: keys)
        XCTAssertEqual(credential.counter, 7)
    }

}
