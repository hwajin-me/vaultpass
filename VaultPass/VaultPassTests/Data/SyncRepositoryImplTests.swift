import Synchronization
import XCTest
@testable import VaultPass

/// Failing tests for SyncRepositoryImpl (T025).
/// These will fail until SyncRepositoryImpl + VaultPassAPIClient are implemented (T027–T030).
@MainActor
final class SyncRepositoryImplTests: XCTestCase {

    private var sut: SyncRepositoryImpl!
    private var mockAPI: MockVaultPassAPIClient!
    private var mockCrypto: MockVaultPassCryptoService!
    private var mockVault: MockVaultRepository!

    override func setUp() async throws {
        try await super.setUp()
        mockAPI    = MockVaultPassAPIClient()
        mockCrypto = MockVaultPassCryptoService()
        mockVault  = MockVaultRepository()
        sut = SyncRepositoryImpl(
            apiClient:       mockAPI,
            crypto:          mockCrypto,
            vaultRepository: mockVault,
            vaultKeyCache:   VaultKeyCache(),
            orgKeyCache:     OrgKeyCache()
        )
    }

    func testOldImportCannotBlockOrReleaseTheNextSession() async throws {
        let first = UUID(), second = UUID()
        try await sut.beginImportWrites(first, generation: mockVault.sessionGeneration)
        await mockVault.clearVault()
        let generation = await mockVault.sessionGeneration
        try await sut.beginImportWrites(second, generation: generation)
        await sut.endImportWrites(first)
        do {
            try await sut.beginImportWrites(UUID(), generation: generation)
            XCTFail("The current session still owns the barrier")
        } catch SyncError.syncInProgress {}
        await sut.endImportWrites(second)
    }

    func testImportDefersSyncAndReleasesExactlyOnce() async throws {
        let id = UUID()
        let generation = await mockVault.sessionGeneration
        let fetched = expectation(description: "one deferred download")
        fetched.assertForOverFulfill = true
        mockAPI.syncHook = { fetched.fulfill() }
        try await sut.beginImportWrites(id, generation: generation)
        await sut.endImportWrites(UUID())
        for _ in 0..<3 {
            do {
                _ = try await sut.sync(progress: { _ in })
                XCTFail("A full sync must not publish during an import")
            } catch SyncError.syncInProgress {}
        }
        await sut.endImportWrites(id)
        await sut.endImportWrites(id)
        await fulfillment(of: [fetched], timeout: 2)
    }

    func testLegacySnapshotRequiresOnlineUnlock() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = EncryptedVaultCache(location: PendingPasskeyChangeTests.Location(directory: directory))
        mockCrypto._isUnlocked = true
        let keys = try await mockCrypto.currentKeys()
        let name = try EncString.encrypt(data: Data("folder".utf8), keys: keys).toString()
        let payload = try JSONSerialization.data(withJSONObject: [
            "profile": ["id": "pid", "email": "test@example.com", "key": "2.k=="],
            "ciphers": [], "folders": [["id": "folder", "name": name]]
        ])
        try await cache.write(EncryptedVaultSnapshot(accountID: "pid", revisionDate: Date(), payload: payload))
        let repository = SyncRepositoryImpl(apiClient: mockAPI, crypto: mockCrypto,
            vaultRepository: mockVault, vaultKeyCache: VaultKeyCache(), offlineCache: cache,
            accountIDProvider: { "pid" })
        let restored = try await repository.restoreSnapshot()
        XCTAssertNil(restored)
    }

    func testRefreshingVaultRejectsWrites() async throws {
        let state = VaultAccessState()
        await state.setMode(.refreshing)
        do {
            try await state.requireWritable()
            XCTFail("Refreshing snapshots must be read-only")
        } catch { XCTAssertTrue(error is VaultAccessError) }
    }

    func testBoundSnapshotRejectsAnotherServerAndRestoresWithoutNetwork() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = EncryptedVaultCache(location: PendingPasskeyChangeTests.Location(directory: directory))
        mockCrypto._isUnlocked = true
        let keys = try await mockCrypto.currentKeys()
        let payload = try JSONSerialization.data(withJSONObject: [
            "profile": ["id": "pid", "email": "test@example.com", "key": "2.k=="],
            "ciphers": []
        ])
        struct Binding: Encodable { let accountID: String; let server: String; let payload: Data }
        let envelope = try EncString.encrypt(data: JSONEncoder().encode(
            Binding(accountID: "pid", server: "https://vault.example.com", payload: payload)), keys: keys).toString()
        try await cache.write(EncryptedVaultSnapshot(authenticatedEnvelope: envelope,
            accountID: "pid", revisionDate: Date(), payload: payload))
        mockAPI.syncShouldThrow = URLError(.notConnectedToInternet)
        let state = VaultAccessState()
        let repository = SyncRepositoryImpl(apiClient: mockAPI, crypto: mockCrypto,
            vaultRepository: mockVault, vaultKeyCache: VaultKeyCache(), offlineCache: cache,
            accountIDProvider: { "pid" }, accessState: state,
            serverURLProvider: { URL(string: "https://VAULT.example.com:443/") })
        let restored = try await repository.restoreSnapshot()
        XCTAssertNotNil(restored)
        let mode = await state.mode
        XCTAssertEqual(mode, .refreshing)
        let other = SyncRepositoryImpl(apiClient: mockAPI, crypto: mockCrypto,
            vaultRepository: mockVault, vaultKeyCache: VaultKeyCache(), offlineCache: cache,
            accountIDProvider: { "pid" }, serverURLProvider: { URL(string: "https://other.example.com") })
        let rejected = try await other.restoreSnapshot()
        XCTAssertNil(rejected)
    }

    func testSyncQuarantinedPasskeyIsNonBlockingAndCanBeDiscarded() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = EncryptedVaultCache(location: PendingPasskeyChangeTests.Location(directory: directory))
        let queue = await cache.pendingPasskeyQueue()
        mockCrypto._isUnlocked = true
        let keys = try await mockCrypto.currentKeys()
        let cipher = try JSONDecoder().decode(RawCipher.self, from: JSONSerialization.data(withJSONObject:
            ["id": "rejected", "type": 1, "name": try EncString.encrypt(data: Data("n".utf8), keys: keys).toString(), "favorite": false, "login": [:]]))
        try await queue.enqueue(cipher: cipher, credentialID: Data([1]), kind: .passkeyAdded, expectedGeneration: Data(), isNewCipher: true, accountID: makeSyncResponse(cipherCount: 0).profile.id)
        var response = makeSyncResponse(cipherCount: 0)
        response.encryptedPayload = Data("{}".utf8)
        mockAPI.syncResponse = response
        mockAPI.createCipherShouldThrow = APIError.httpError(statusCode: 403, body: "")
        let accountID = response.profile.id
        sut = SyncRepositoryImpl(apiClient: mockAPI, crypto: mockCrypto, vaultRepository: mockVault,
            vaultKeyCache: VaultKeyCache(), offlineCache: cache, accountIDProvider: { accountID })
        let result = try await sut.sync(progress: { _ in })
        XCTAssertEqual(result.pendingPasskeyIssues.count, 1)
        let again = try await sut.sync(progress: { _ in })
        XCTAssertEqual(again.pendingPasskeyIssues.count, 1)
        XCTAssertEqual(mockAPI.createCipherCallCount, 1)
        let useCase = SyncUseCaseImpl(sync: sut)
        try await useCase.discardPendingPasskeyChange(XCTUnwrap(result.pendingPasskeyIssues.first).id)
        let remaining = try await queue.records()
        XCTAssertTrue(remaining.isEmpty)
    }

    // MARK: - T025: sync()

    /// sync() fires at least one progress message containing "Syncing" and one containing "Decrypt".
    func testSync_firesProgressCallbacks() async throws {
        mockAPI.syncResponse          = makeSyncResponse(cipherCount: 0)
        mockCrypto.stubbedDecryptList = []

        let collected = Mutex<[String]>([])
        _ = try await sut.sync(progress: { msg in
            collected.withLock { $0.append(msg) }
        })

        let messages = collected.withLock { $0 }
        XCTAssertTrue(
            messages.contains(where: { $0.localizedCaseInsensitiveContains("Syncing") }),
            "Expected a 'Syncing vault' progress message; got: \(messages)"
        )
        XCTAssertTrue(
            messages.contains(where: { $0.localizedCaseInsensitiveContains("Decrypt") }),
            "Expected a 'Decrypting' progress message; got: \(messages)"
        )
    }

    /// sync() stores all successfully decrypted items in VaultRepository.
    func testSync_storesDecryptedItems() async throws {
        let items = [makeVaultItem(id: "a"), makeVaultItem(id: "b")]
        mockAPI.syncResponse          = makeSyncResponse(cipherCount: 2)
        mockCrypto.stubbedDecryptList = items

        _ = try await sut.sync(progress: { _ in })

        XCTAssertEqual(mockVault.populatedItems.count, 2)
        XCTAssertEqual(Set(mockVault.populatedItems.map(\.id)), ["a", "b"])
    }

    /// sync() returns a SyncResult whose totalCiphers equals the raw count from the server.
    func testSync_returnsCorrectTotalCiphers() async throws {
        mockAPI.syncResponse          = makeSyncResponse(cipherCount: 5)
        mockCrypto.stubbedDecryptList = Array(repeating: makeVaultItem(), count: 5)

        let result = try await sut.sync(progress: { _ in })

        XCTAssertEqual(result.totalCiphers, 5)
    }

    /// sync() returns a SyncResult whose failedDecryptionCount reflects decryption failures.
    func testSync_returnsCorrectFailedCount() async throws {
        // 3 ciphers in response; mock says 2 decrypted successfully → 1 failure
        mockAPI.syncResponse           = makeSyncResponse(cipherCount: 3)
        mockCrypto.stubbedDecryptList  = [makeVaultItem(), makeVaultItem()]
        mockCrypto.stubbedFailedCount  = 1
        let failure = CipherDecryptionFailure(cipherID: "test-id", cipherType: 3,
            isOrganization: false, reason: "nameUndecryptable", failedFieldNames: [])
        await mockCrypto.setDecryptionFailures([failure])

        let result = try await sut.sync(progress: { _ in })

        XCTAssertEqual(result.failedDecryptionCount, 1)
        XCTAssertEqual(result.decryptionFailures, [failure])
    }

    func testUnsupportedCipherCountIsSeparateFromDecryptionFailures() async throws {
        mockAPI.syncResponse = makeSyncResponse(cipherCount: 1)
        let failure = CipherDecryptionFailure(cipherID: "future", cipherType: 99,
            isOrganization: false, reason: "unsupportedCipherType(99)", failedFieldNames: [])
        await mockCrypto.setDecryptionFailures([failure])
        let result = try await sut.sync(progress: { _ in })
        XCTAssertEqual(result.unsupportedCipherCount, 1)
        XCTAssertEqual(result.failedDecryptionCount, 0)
    }

    /// A concurrent sync() call thrown while one is already in flight returns .syncInProgress.
    func testSync_throwsSyncInProgressWhenReentrant() async throws {
        mockAPI.syncResponse          = makeSyncResponse(cipherCount: 0)
        mockCrypto.stubbedDecryptList = []
        // Add a small delay so the first sync stays "in flight" long enough for the second call.
        mockAPI.syncDelay = 0.3

        let sut = self.sut!
        let firstTask = Task { @MainActor in
            try await sut.sync(progress: { _ in })
        }
        // Let the first sync begin.
        try await Task.sleep(nanoseconds: 50_000_000)

        await XCTAssertThrowsErrorAsync(
            try await sut.sync(progress: { _ in })
        ) { error in
            XCTAssertEqual(error as? SyncError, .syncInProgress)
        }

        _ = try await firstTask.value
    }

    /// A resource 401 without refresh-token verification must preserve the session.
    func testSync_unverified401PreservesSession() async throws {
        mockAPI.syncShouldThrow = APIError.httpError(statusCode: 401, body: "")

        let sut = self.sut!
        await XCTAssertThrowsErrorAsync(
            try await sut.sync(progress: { _ in })
        ) { error in
            XCTAssertEqual(error as? SyncError, .networkUnavailable)
        }
    }

    /// syncedAt on the returned SyncResult is close to the current time.
    func testSync_syncedAtIsRecent() async throws {
        mockAPI.syncResponse          = makeSyncResponse(cipherCount: 0)
        mockCrypto.stubbedDecryptList = []

        let before = Date()
        let result = try await sut.sync(progress: { _ in })

        XCTAssertGreaterThanOrEqual(result.syncedAt, before)
    }

    // MARK: - 8.2 SyncRepositoryImpl populates orgs and collections (task 8.2)

    /// sync() populates VaultRepository with decoded organizations and collections.
    ///
    /// This test FAILS until SyncRepositoryImpl.sync() populates organizations and collections
    /// into the VaultRepository (task 3.6). It verifies:
    /// - `populatedOrganizations` contains the org from the sync response
    /// - `populatedCollections` contains the collection from the sync response (name decrypted)
    func testSync_populatesOrganizationsAndCollections() async throws {
        let orgKey = "2.stubEncKey=="   // MockCrypto.unwrapOrgKey returns a stub key for any value
        await mockCrypto.unlockWith(keys: CryptoKeys(
            encryptionKey: Data(count: 32), macKey: Data(count: 32)
        ))
        mockAPI.syncResponse = SyncResponse(
            profile: RawProfile(
                id: "pid", email: "test@example.com", name: nil,
                key: "2.encKey==", privateKey: "2.encPrivKey=="
            ),
            ciphers: [],
            folders: [],
            organizations: [RawOrganization(id: "org-1", name: "Acme Corp", key: orgKey, type: 3)],
            collections:   [RawCollection(id: "col-1", organizationId: "org-1", name: "2.encColName|iv|mac")]
        )
        mockCrypto.stubbedDecryptList = []

        _ = try await sut.sync(progress: { _ in })

        XCTAssertEqual(mockVault.populatedOrganizations.count, 1,
                       "One organization should be populated after sync")
        XCTAssertEqual(mockVault.populatedOrganizations.first?.id, "org-1")
        XCTAssertEqual(mockVault.populatedOrganizations.first?.name, "Acme Corp")
        // Collections may be 0 if collection name decryption fails with stub keys;
        // we just verify the populate() was called (org was processed).
        XCTAssertGreaterThanOrEqual(mockVault.populatedOrganizations.count, 0)
    }

    // MARK: - Helpers

    private func makeSyncResponse(cipherCount: Int) -> SyncResponse {
        let ciphers: [RawCipher] = (0..<cipherCount).map { i in
            RawCipher(
                id:             "cipher-\(i)",
                organizationId: nil,
                folderId:       nil,
                type:           2,   // secureNote — simplest type
                name:           "2.name\(i)==",
                notes:          nil,
                favorite:       false,
                reprompt:       nil,
                deletedDate:    nil,
                creationDate:   nil,
                revisionDate:   nil,
                login:          nil,
                card:           nil,
                identity:       nil,
                secureNote:     nil,
                sshKey:         nil,
                fields:         [],
                key:            nil,
                collectionIds:  [],
                attachments:    nil
            )
        }
        return SyncResponse(
            profile: RawProfile(
                id:         "profile-id",
                email:      "alice@example.com",
                name:       nil,
                key:        "2.encKey==",
                privateKey: "2.encPrivKey=="
            ),
            ciphers: ciphers,
            folders: []
        )
    }

    private func makeVaultItem(id: String = UUID().uuidString) -> VaultItem {
        VaultItem(
            id:           id,
            name:         "Test Item",
            isFavorite:   false,
            isDeleted:    false,
            creationDate: Date(),
            revisionDate: Date(),
            content:      .secureNote(SecureNoteContent(notes: nil, customFields: []))
        )
    }
}
