import XCTest
@testable import VaultPass

/// The vault-mutation hook keeps the system AutoFill index in step without waiting for sync.
final class CredentialIdentityHookTests: XCTestCase {
    private actor RecordingStore: CredentialIdentityStore {
        var history: [[CredentialIdentityRecord]] = []
        func replace(_ identities: [CredentialIdentityRecord]) async throws { history.append(identities) }
    }
    private actor Items {
        var value: [VaultItem]
        init(_ value: [VaultItem]) { self.value = value }
        func set(_ items: [VaultItem]) { value = items }
    }
    private struct Locked: Error {}

    private static func login(_ id: String, totp: String? = nil, deleted: Bool = false, reprompt: Int = 0) -> VaultItem {
        VaultItem(id: id, name: "SECRET-NAME", isFavorite: false, isDeleted: deleted, creationDate: Date(), revisionDate: Date(),
                  content: .login(LoginContent(username: "user-" + id, password: "SECRET", uris: [.init(uri: "https://\(id).test", matchType: nil)],
                                               totp: totp, notes: nil, customFields: [])), reprompt: reprompt)
    }

    func testDeleteAndRestoreUpdateTheIndexImmediately() async throws {
        let store = RecordingStore()
        let sync = CredentialIdentitySync(store: store)
        let items = Items([Self.login("a"), Self.login("b")])
        await sync.vaultItemsChanged { await items.value }
        var latest = await store.history.last ?? []
        XCTAssertEqual(Set(latest.map(\.recordIdentifier)), ["a", "b"])
        await items.set([Self.login("a"), Self.login("b", deleted: true)])
        await sync.vaultItemsChanged { await items.value }
        latest = await store.history.last ?? []
        XCTAssertEqual(latest.map(\.recordIdentifier), ["a"])
        await items.set([Self.login("a"), Self.login("b")])
        await sync.vaultItemsChanged { await items.value }
        latest = await store.history.last ?? []
        XCTAssertEqual(Set(latest.map(\.recordIdentifier)), ["a", "b"])
        let everything = await store.history
        XCTAssertFalse(String(describing: everything).contains("SECRET"))
    }

    func testRepromptAndCodesAreIndexedCorrectly() async throws {
        let store = RecordingStore()
        let sync = CredentialIdentitySync(store: store)
        await sync.vaultItemsChanged { [Self.login("code", totp: "JBSWY3DPEHPK3PXP"), Self.login("guarded", reprompt: 1)] }
        let records = await store.history.last ?? []
        XCTAssertEqual(records.filter(\.oneTimeCode).map(\.recordIdentifier), ["code"])
        XCTAssertFalse(records.contains { $0.recordIdentifier == "guarded" })
    }

    func testLateSnapshotCannotPutADeletedLoginBackInQuickType() async {
        let store = RecordingStore()
        let sync = CredentialIdentitySync(store: store)
        await sync.vaultItemsChanged {
            await sync.vaultItemsChanged { [Self.login("added")] }
            return [Self.login("deleted")]
        }
        let history = await store.history
        XCTAssertEqual(history.map { $0.map(\.recordIdentifier) }, [["added"]])
    }

    func testFailedStoreWriteCanRetryWithoutChangingRanks() async {
        actor TransientStore: CredentialIdentityStore {
            var attempts = 0
            func replace(_ identities: [CredentialIdentityRecord]) throws {
                attempts += 1
                if attempts == 1 { throw Locked() }
            }
        }
        let store = TransientStore()
        let sync = CredentialIdentitySync(store: store)
        await sync.vaultItemsChanged { [Self.login("new")] }
        await sync.preferencesChanged { [Self.login("new")] }
        await sync.preferencesChanged { [Self.login("new")] }
        let attempts = await store.attempts
        XCTAssertEqual(attempts, 2)
    }

    func testLockDuringReadWinsAndUnavailableVaultChangesNothing() async throws {
        let store = RecordingStore()
        let sync = CredentialIdentitySync(store: store)
        await sync.vaultItemsChanged { throw Locked() }
        let untouched = await store.history
        XCTAssertTrue(untouched.isEmpty)
        await sync.vaultItemsChanged {
            await sync.clear()
            return [Self.login("late")]
        }
        let history = await store.history
        XCTAssertEqual(history.last, [], "A clear() that happens during the read must not be overwritten")
    }
}
