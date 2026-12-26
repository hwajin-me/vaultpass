import XCTest
@testable import VaultPass

/// Sync performance paths: decrypted items are reused only while everything they depend on
/// is unchanged, and an unchanged offline snapshot is not rewritten.
@MainActor
final class SyncReuseTests: XCTestCase {

    private var directories: [URL] = []

    override func tearDown() async throws {
        for directory in directories where FileManager.default.fileExists(atPath: directory.path) {
            try FileManager.default.removeItem(at: directory)
        }
        directories = []
        try await super.tearDown()
    }

    private static let baseFields: [String: Any] = [
        "id": "c1", "type": 2, "name": "2.name==", "favorite": false,
        "revisionDate": "2026-01-01T00:00:00Z", "secureNote": ["type": 0], "collectionIds": [],
        "edit": true, "viewPassword": true
    ]

    private static func cipher(_ changes: [String: Any] = [:]) throws -> RawCipher {
        let fields = baseFields.merging(changes) { _, new in new }
        return try JSONDecoder().decode(RawCipher.self, from: JSONSerialization.data(withJSONObject: fields))
    }

    /// Every input that changes what decryption produces or what the user may do.
    private static let changes: [(String, [String: Any])] = [
        ("key", ["key": "2.itemKey=="]),
        ("folder", ["folderId": "folder-2"]),
        ("collections", ["collectionIds": ["collection-1"]]),
        ("edit permission", ["edit": false]),
        ("view password permission", ["viewPassword": false]),
        ("permissions", ["permissions": ["delete": false, "restore": true]]),
        ("attachments", ["attachments": [["id": "a1", "fileName": "2.f==", "key": "2.k==", "size": "10", "sizeName": "10 B"]]]),
        ("revision", ["revisionDate": "2026-02-01T00:00:00Z"]),
        ("ciphertext", ["name": "2.other=="]),
    ]

    func testDigest_changesWithEveryDependency() throws {
        let base = SyncRepositoryImpl.digests(of: [try Self.cipher()])["c1"]
        XCTAssertNotNil(base)
        XCTAssertEqual(SyncRepositoryImpl.digests(of: [try Self.cipher()])["c1"], base)
        for (name, change) in Self.changes {
            XCTAssertNotEqual(SyncRepositoryImpl.digests(of: [try Self.cipher(change)])["c1"], base, name)
        }
    }

    func testDigest_duplicateIDsAreNeverReused() throws {
        XCTAssertNil(SyncRepositoryImpl.digests(of: [try Self.cipher(), try Self.cipher()])["c1"])
    }

    /// A login whose nested values (URIs, custom fields, history, unknown extras) all count.
    private static let login: [String: Any] = [
        "type": 1, "secureNote": NSNull(),
        "login": ["username": "2.u==", "password": "2.p==", "totp": "2.t==",
                  "uris": [["uri": "2.a==", "match": 0]]],
        "fields": [["type": 1, "name": "2.fn==", "value": "2.fv==", "linkedId": NSNull()]],
        "passwordHistory": [["password": "2.old==", "lastUsedDate": "2025-12-01T00:00:00Z"]],
        "future": ["level": 1, "tags": ["a", "b"]],
    ]

    private static let nestedChanges: [(String, [String: Any])] = [
        ("password", ["login": ["username": "2.u==", "password": "2.p2==", "totp": "2.t==", "uris": [["uri": "2.a==", "match": 0]]]]),
        ("uri match", ["login": ["username": "2.u==", "password": "2.p==", "totp": "2.t==", "uris": [["uri": "2.a==", "match": 3]]]]),
        ("custom field", ["fields": [["type": 1, "name": "2.fn==", "value": "2.fv2==", "linkedId": NSNull()]]]),
        ("password history", ["passwordHistory": [["password": "2.old2==", "lastUsedDate": "2025-12-01T00:00:00Z"]]]),
        ("unknown nested number", ["future": ["level": 2, "tags": ["a", "b"]]]),
        ("unknown number as text", ["future": ["level": "1", "tags": ["a", "b"]]]),
        ("unknown array boundary", ["future": ["level": 1, "tags": ["ab"]]]),
    ]

    func testDigest_detectsNestedChanges() throws {
        let base = SyncRepositoryImpl.digests(of: [try Self.cipher(Self.login)])["c1"]
        XCTAssertNotNil(base)
        XCTAssertEqual(SyncRepositoryImpl.digests(of: [try Self.cipher(Self.login)])["c1"], base)
        for (name, change) in Self.nestedChanges {
            let changed = Self.login.merging(change) { _, new in new }
            XCTAssertNotEqual(SyncRepositoryImpl.digests(of: [try Self.cipher(changed)])["c1"], base, name)
        }
    }

    /// Unknown fields live in dictionaries whose iteration order differs between equal
    /// values; the digest must not.
    func testCanonicalDigest_ignoresDictionaryOrder() throws {
        let keys = (0..<64).map { "key\($0)" }
        var forward: [String: JSONValue] = [:]
        for key in keys { forward[key] = .object(["inner": .string(key), "n": .int(1)]) }
        var backward: [String: JSONValue] = [:]
        backward.reserveCapacity(1024)
        for key in keys.reversed() { backward[key] = .object(["n": .int(1), "inner": .string(key)]) }
        XCTAssertEqual(try Self.canonical(forward), try Self.canonical(backward))
    }

    func testCanonicalDigest_tellsTypesAndBoundariesApart() throws {
        let values: [(String, JSONValue)] = [
            ("null", .null), ("false", .bool(false)), ("true", .bool(true)),
            ("int", .int(1)), ("double", .double(1)), ("string", .string("1")),
            ("empty string", .string("")), ("empty array", .array([])), ("empty object", .object([:])),
            ("one string", .array([.string("ab")])), ("two strings", .array([.string("a"), .string("b")])),
            ("object", .object(["a": .string("b")])), ("pair", .array([.string("a"), .string("b"), .null])),
        ]
        var seen: [Data: String] = [:]
        for (name, value) in values {
            let digest = try Self.canonical(value)
            XCTAssertNil(seen[digest], "\(name) collides with \(seen[digest] ?? "")")
            seen[digest] = name
        }
    }

    /// Two values appended in sequence differ from the same bytes split another way.
    func testCanonicalDigest_sequenceIsUnambiguous() throws {
        var first = CanonicalDigest()
        try first.append("ab"); try first.append("c")
        var second = CanonicalDigest()
        try second.append("a"); try second.append("bc")
        XCTAssertNotEqual(first.finalize(), second.finalize())
    }

    private static func canonical<T: Encodable>(_ value: T) throws -> Data {
        var digest = CanonicalDigest()
        try digest.append(value)
        return digest.finalize()
    }

    // MARK: - Reuse through a real sync

    private struct Fixture {
        let sync: SyncRepositoryImpl
        let vault: VaultRepositoryImpl
        let api: MockVaultPassAPIClient
        let crypto: MockVaultPassCryptoService
        let snapshotFile: URL
    }

    private func makeFixture(offline: Bool = false) async -> Fixture {
        let api = MockVaultPassAPIClient()
        let crypto = MockVaultPassCryptoService()
        await crypto.unlockWith(keys: CryptoKeys(encryptionKey: Data(repeating: 1, count: 32), macKey: Data(repeating: 2, count: 32)))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        directories.append(directory)
        let vault = VaultRepositoryImpl(apiClient: api, crypto: crypto, accessState: VaultAccessState())
        let cache: EncryptedVaultCache? = offline ? EncryptedVaultCache(location: ReuseTestCacheLocation(directory: directory)) : nil
        var account: (@MainActor @Sendable () throws -> String?)?
        if offline { account = { "profile-id" } }
        var server: (@MainActor @Sendable () -> URL?)?
        if offline { server = { URL(string: "https://vault.example.com") } }
        let sync = SyncRepositoryImpl(
            apiClient: api, crypto: crypto, vaultRepository: vault, vaultKeyCache: VaultKeyCache(),
            offlineCache: cache, accountIDProvider: account, serverURLProvider: server)
        return Fixture(sync: sync, vault: vault, api: api, crypto: crypto,
                       snapshotFile: directory.appendingPathComponent(EncryptedVaultCache.fileName(for: "profile-id")))
    }

    private static func item(id: String = "c1", revision: String = "2026-01-01T00:00:00Z") -> VaultItem {
        VaultItem(id: id, name: "Note", isFavorite: false, isDeleted: false,
                  creationDate: Date(timeIntervalSince1970: 0),
                  revisionDate: ISO8601DateFormatter().date(from: revision)!,
                  content: .secureNote(SecureNoteContent(notes: nil, customFields: [])))
    }

    /// The mock decrypts whatever `decrypted` holds, whatever it is given: an item that
    /// appears although `decrypted` is empty was reused.
    @discardableResult
    private func sync(_ fixture: Fixture, ciphers: [RawCipher], decrypted: [VaultItem], payload: String = "{}") async throws -> [String] {
        var response = SyncResponse(
            profile: RawProfile(id: "profile-id", email: "user@example.com", name: nil, key: "2.k==", privateKey: nil),
            ciphers: ciphers)
        response.encryptedPayload = Data(payload.utf8)
        fixture.api.syncResponse = response
        fixture.crypto.stubbedDecryptList = decrypted
        _ = try await fixture.sync.sync(progress: { _ in })
        return try await fixture.vault.allItems().map(\.id)
    }

    func testUnchangedItem_isReused() async throws {
        let fixture = await makeFixture()
        try await sync(fixture, ciphers: [try Self.cipher()], decrypted: [Self.item()])
        let second = try await sync(fixture, ciphers: [try Self.cipher()], decrypted: [])
        XCTAssertEqual(second, ["c1"])
    }

    func testUnchangedVault_reusesEveryItem() async throws {
        let ids = ["c1", "c2", "c3"]
        let ciphers = try ids.map { try Self.cipher(Self.login.merging(["id": $0]) { _, new in new }) }
        let fixture = await makeFixture()
        try await sync(fixture, ciphers: ciphers, decrypted: ids.map { Self.item(id: $0) })
        let second = try await sync(fixture, ciphers: ciphers, decrypted: [])
        XCTAssertEqual(Set(second), Set(ids))
    }

    func testOneChangedField_decryptsOnlyThatItem() async throws {
        let ids = ["c1", "c2", "c3"]
        let ciphers = try ids.map { try Self.cipher(Self.login.merging(["id": $0]) { _, new in new }) }
        var edited = Self.login.merging(Self.nestedChanges[0].1) { _, new in new }
        edited["id"] = "c2"
        let fixture = await makeFixture()
        try await sync(fixture, ciphers: ciphers, decrypted: ids.map { Self.item(id: $0) })
        let second = try await sync(fixture, ciphers: [ciphers[0], try Self.cipher(edited), ciphers[2]], decrypted: [])
        XCTAssertEqual(Set(second), ["c1", "c3"], "the edited login was reused although its password changed")
    }

    func testChangedItem_isDecryptedAgain() async throws {
        for (name, change) in Self.changes {
            let fixture = await makeFixture()
            try await sync(fixture, ciphers: [try Self.cipher()], decrypted: [Self.item()])
            let second = try await sync(fixture, ciphers: [try Self.cipher(change)], decrypted: [])
            XCTAssertEqual(second, [], "\(name) change reused a stale item")
        }
    }

    /// Favorite changes keep the revision. When another device undoes one, the server's copy equals
    /// the remembered one, but the local item still carries the edit.
    func testLocalFavoriteUndoneElsewhere_isNotReused() async throws {
        let fixture = await makeFixture()
        try await sync(fixture, ciphers: [try Self.cipher()], decrypted: [Self.item()])
        let stored = try await fixture.vault.allItems()
        var draft = DraftVaultItem(try XCTUnwrap(stored.first))
        draft.isFavorite = true
        let edited = try await fixture.vault.update(draft)
        XCTAssertTrue(edited.isFavorite)

        try await sync(fixture, ciphers: [try Self.cipher()], decrypted: [Self.item()])
        let after = try await fixture.vault.allItems()
        XCTAssertEqual(after.map(\.isFavorite), [false])
    }

    func testDeletedItem_isDropped() async throws {
        let fixture = await makeFixture()
        try await sync(fixture, ciphers: [try Self.cipher()], decrypted: [Self.item()])
        let second = try await sync(fixture, ciphers: [], decrypted: [])
        XCTAssertEqual(second, [])
    }

    func testLockAndUnlock_invalidatesReuse() async throws {
        let fixture = await makeFixture()
        try await sync(fixture, ciphers: [try Self.cipher()], decrypted: [Self.item()])
        await fixture.crypto.lockVault()
        await fixture.crypto.unlockWith(keys: CryptoKeys(encryptionKey: Data(repeating: 3, count: 32), macKey: Data(repeating: 4, count: 32)))
        let second = try await sync(fixture, ciphers: [try Self.cipher()], decrypted: [])
        XCTAssertEqual(second, [])
    }

    // MARK: - Offline snapshot

    func testUnchangedSnapshot_isNotRewritten() async throws {
        let fixture = await makeFixture(offline: true)
        try await sync(fixture, ciphers: [], decrypted: [], payload: #"{"v":1}"#)
        let first = try Data(contentsOf: fixture.snapshotFile)
        // The envelope uses a random IV, so a rewrite always changes the file.
        try await sync(fixture, ciphers: [], decrypted: [], payload: #"{"v":1}"#)
        XCTAssertEqual(try Data(contentsOf: fixture.snapshotFile), first)
        try await sync(fixture, ciphers: [], decrypted: [], payload: #"{"v":2}"#)
        XCTAssertNotEqual(try Data(contentsOf: fixture.snapshotFile), first)
    }
}

private struct ReuseTestCacheLocation: EncryptedVaultCacheLocation {
    let directory: URL
}
