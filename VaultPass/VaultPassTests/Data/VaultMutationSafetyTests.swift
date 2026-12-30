import XCTest
@testable import VaultPass

@MainActor
final class VaultMutationSafetyTests: XCTestCase {
    private let keys = CryptoKeys(encryptionKey: Data(repeating: 1, count: 32), macKey: Data(repeating: 2, count: 32))

    private func repository(_ api: MockVaultPassAPIClient) async -> VaultRepositoryImpl {
        let crypto = MockVaultPassCryptoService()
        crypto.stubbedVaultKeys = keys
        await crypto.unlockWith(keys: keys)
        let repository = VaultRepositoryImpl(apiClient: api, crypto: crypto)
        await repository.populate(items: [], folders: [], organizations: [], collections: [], syncedAt: Date())
        return repository
    }

    private func note(_ name: String) -> DraftVaultItem {
        var draft = DraftVaultItem.blank(type: .secureNote)
        draft.name = name
        return draft
    }

    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        func increment() { lock.lock(); value += 1; lock.unlock() }
        var count: Int { lock.lock(); defer { lock.unlock() }; return value }
    }

    func testRepeatedCreateOfOneDraftMakesOneItem() async throws {
        let api = MockVaultPassAPIClient()
        let repository = await repository(api)
        let draft = note("Once")
        async let first = repository.create(draft)
        async let second = repository.create(draft)
        let (a, b) = try await (first, second)
        XCTAssertEqual(a.id, b.id)
        XCTAssertEqual(api.createCipherCallCount, 1)
        let reply1 = try await repository.allItems()
        XCTAssertEqual(try reply1.count, 1)
    }

    func testBulkChangesRebuildAndNotifyOnce() async throws {
        let api = MockVaultPassAPIClient()
        let repository = await repository(api)
        let counter = Counter()
        await repository.setOnItemsChanged { counter.increment() }
        await repository.beginBulkChanges()
        for index in 0..<50 { _ = try await repository.create(note("Item \(index)")) }
        XCTAssertEqual(counter.count, 0)
        let reply2 = try await repository.allItems()
        XCTAssertEqual(try reply2.count, 0, "Lists rebuild once, at the end")
        await repository.endBulkChanges()
        XCTAssertEqual(counter.count, 1)
        let reply3 = try await repository.allItems()
        XCTAssertEqual(try reply3.count, 50)
    }

    /// Holds the first writer inside its item lease (its change notification waits here).
    private final class Gate: @unchecked Sendable {
        private let lock = NSLock()
        private var waiting: CheckedContinuation<Void, Never>?
        private var opened = false
        var isHolding: Bool { lock.withLock { waiting != nil } }
        func wait() async {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let resumeNow = lock.withLock { () -> Bool in
                    if opened { return true }
                    waiting = continuation
                    return false
                }
                if resumeNow { continuation.resume() }
            }
        }
        func open() {
            let continuation = lock.withLock { () -> CheckedContinuation<Void, Never>? in
                opened = true
                defer { waiting = nil }
                return waiting
            }
            continuation?.resume()
        }
    }

    private func holdFirstWriter(_ repository: VaultRepositoryImpl, id: String, gate: Gate) async throws -> Task<Void, Error> {
        await repository.setOnItemsChanged { await gate.wait() }
        let first = Task { try await repository.deleteItem(id: id) }
        for _ in 0..<200 where !gate.isHolding { try await Task.sleep(nanoseconds: 5_000_000) }
        XCTAssertTrue(gate.isHolding, "First writer holds the item")
        return first
    }

    func testBulkMoveWaitsForTheItemWriter() async throws {
        let repository = await repository(MockVaultPassAPIClient())
        let item = try await repository.create(note("Moving"))
        let generation = await repository.sessionGeneration
        let lease = try await repository.acquireItem(item.id, generation: generation)
        let move = Task { try await repository.moveItemsToFolder(itemIds: [item.id, item.id], folderId: "folder") }
        try await Task.sleep(nanoseconds: 50_000_000)
        move.cancel()
        await repository.releaseItem(lease)
        do {
            try await move.value
            XCTFail("A move must wait for the current writer and honor cancellation")
        } catch is CancellationError {}
        try await repository.moveItemsToFolder(itemIds: [item.id], folderId: "folder")
    }

    func testQueuedWriterCancelledWhileWaitingGivesUpAndItemStaysUsable() async throws {
        let api = MockVaultPassAPIClient()
        let repository = await repository(api)
        let item = try await repository.create(note("Queued"))
        let gate = Gate()
        let first = try await holdFirstWriter(repository, id: item.id, gate: gate)
        let second = Task { try await repository.deleteItem(id: item.id) }
        try await Task.sleep(nanoseconds: 20_000_000)
        second.cancel()
        do {
            try await second.value
            XCTFail("A cancelled waiter must not run")
        } catch is CancellationError {}
        XCTAssertEqual(api.softDeleteCallCount, 1, "The cancelled waiter sent nothing")
        gate.open()
        try await first.value
        await repository.setOnItemsChanged(nil)
        try await repository.deleteItem(id: item.id)
        XCTAssertEqual(api.softDeleteCallCount, 2, "The item is free again")
    }

    func testLockReleasesQueuedWritersAndNothingStaysBusy() async throws {
        let api = MockVaultPassAPIClient()
        let repository = await repository(api)
        let item = try await repository.create(note("Locked"))
        let gate = Gate()
        let first = try await holdFirstWriter(repository, id: item.id, gate: gate)
        let second = Task { try await repository.deleteItem(id: item.id) }
        try await Task.sleep(nanoseconds: 20_000_000)
        await repository.clearVault()
        do {
            try await second.value
            XCTFail("A queued writer must stop at lock")
        } catch VaultError.vaultLocked {}
        gate.open()
        _ = try? await first.value
        await repository.setOnItemsChanged(nil)
        await repository.populate(items: [item], folders: [], organizations: [], collections: [], syncedAt: Date())
        try await repository.deleteItem(id: item.id)
        XCTAssertEqual(api.softDeleteCallCount, 2, "Only the first writer and the post-unlock writer reached the server")
    }

    func testNoNotificationAndNoItemAfterLock() async throws {
        let api = MockVaultPassAPIClient()
        let repository = await repository(api)
        let counter = Counter()
        await repository.setOnItemsChanged { counter.increment() }
        await repository.beginBulkChanges()
        _ = try await repository.create(note("Before lock"))
        await repository.clearVault()
        await repository.endBulkChanges()
        XCTAssertEqual(counter.count, 0)
        let reply4 = try await repository.allItems()
        XCTAssertTrue(try reply4.isEmpty)
    }

    func testRealRemoteEditStillConflictsAndIsShown() async throws {
        let api = MockVaultPassAPIClient()
        let repository = await repository(api)
        let object: [String: Any] = ["id": "item", "type": 2, "favorite": false, "revisionDate": "2026-12-16T01:00:00Z",
            "name": try EncString.encrypt(data: Data("Mine".utf8), keys: keys).toString(), "secureNote": ["type": 0]]
        let raw = try JSONDecoder().decode(RawCipher.self, from: JSONSerialization.data(withJSONObject: object))
        let item = try CipherMapper().map(raw: raw, vaultKeys: keys).item
        await repository.populate(items: [item], folders: [], organizations: [], collections: [], syncedAt: Date())
        var remote = object
        remote["revisionDate"] = "2026-12-16T02:00:00Z"
        remote["name"] = try EncString.encrypt(data: Data("Theirs".utf8), keys: keys).toString()
        api.fetchCipherResponse = try JSONDecoder().decode(RawCipher.self, from: JSONSerialization.data(withJSONObject: remote))
        api.updateCipherShouldThrow = VaultError.revisionConflict
        var draft = DraftVaultItem(item)
        draft.name = "Edited"
        do {
            _ = try await repository.update(draft)
            XCTFail("A content change made elsewhere must conflict")
        } catch {
            guard case VaultError.revisionConflict = error else { return XCTFail("Unexpected \(error)") }
        }
        XCTAssertEqual(api.updateCipherCallCount, 1, "No blind retry over another client's edit")
        let reply5 = try await repository.itemDetail(id: "item")
        XCTAssertEqual(try reply5.name, "Theirs")
    }
}

@MainActor
final class CredentialReimportTests: XCTestCase {
    func testReimportOfNotesAndPasskeysIsMarkedDuplicate() async throws {
        let existingNote = VaultItem(id: "n", name: "Wi-Fi", isFavorite: false, isDeleted: true,
            creationDate: .distantPast, revisionDate: .distantPast,
            content: .secureNote(.init(notes: "body", customFields: [])))
        let passkey = PasskeySummary(rpId: "example.com", userName: "a", creationDate: Date(),
                                     credentialId: Data([7]), userHandle: Data([1]))
        let existingLogin = VaultItem(id: "l", name: "Site", isFavorite: false, isDeleted: false,
            creationDate: .distantPast, revisionDate: .distantPast,
            content: .login(LoginContent(username: nil, password: nil, uris: [], totp: nil, notes: nil,
                                         customFields: [], passkeys: [passkey])))
        let vault = MockVaultRepository()
        vault.populate(items: [existingNote, existingLogin], folders: [], organizations: [], collections: [], syncedAt: Date())
        let service = ReimportServiceFixture()
        let reimportedLogin = VaultItem(id: "x", name: "Other name", isFavorite: false, isDeleted: false,
            creationDate: Date(), revisionDate: Date(),
            content: .login(LoginContent(username: nil, password: nil, uris: [], totp: nil, notes: nil, customFields: [],
                passkeys: [PasskeySummary(rpId: "EXAMPLE.com", userName: "a", creationDate: nil, credentialId: Data([7]))])))
        let reimportedNote = VaultItem(id: "y", name: "Wi-Fi", isFavorite: true, isDeleted: false,
            creationDate: Date(), revisionDate: Date(), content: .secureNote(.init(notes: "body", customFields: [])))
        service.batch.drafts = [DraftVaultItem(reimportedLogin), DraftVaultItem(reimportedNote)]
        let preview = try await ImportCredentialsUseCaseImpl(service: service, vault: vault).execute(token: UUID())
        XCTAssertEqual(preview.entries.map(\.isDuplicate), [true, true])
    }
}

@MainActor
private final class ReimportServiceFixture: CredentialExchangeService {
    var batch = CredentialImportBatch(drafts: [], pending: [])
    func receive(token: UUID) async throws -> CredentialImportBatch { batch }
    func send(items: [VaultItem], expectedGeneration: UInt64) async throws -> CredentialExportSummary {
        .init(exportedItems: items.count, skippedAttachments: 0, skippedItems: 0, skippedPasskeys: 0)
    }
}
