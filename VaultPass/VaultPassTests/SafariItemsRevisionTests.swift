import XCTest
@testable import VaultPass

/// The vault's items revision lets the Safari bridge reuse its site index without a pass
/// over every item when nothing changed.
@MainActor
final class SafariItemsRevisionTests: XCTestCase {
    private static func note(_ id: String) -> VaultItem {
        VaultItem(id: id, name: id, isFavorite: false, isDeleted: false, creationDate: Date(timeIntervalSince1970: 0),
                  revisionDate: Date(timeIntervalSince1970: 0), content: .secureNote(SecureNoteContent(notes: nil, customFields: [])))
    }

    private static func login(_ id: String, host: String) -> VaultItem {
        VaultItem(id: id, name: id, isFavorite: false, isDeleted: false, creationDate: Date(timeIntervalSince1970: 0),
                  revisionDate: Date(timeIntervalSince1970: 0),
                  content: .login(LoginContent(username: id, password: "pw", uris: [.init(uri: "https://" + host, matchType: nil)],
                                               totp: nil, notes: nil, customFields: [])))
    }

    /// A sync that downloaded before an edit must not install its older copy over the edit.
    func testASyncDoesNotUndoAnEditMadeWhileItRan() async throws {
        let vault = VaultRepositoryImpl(apiClient: MockVaultPassAPIClient(), crypto: MockVaultPassCryptoService())
        await vault.populate(items: [Self.note("a"), Self.note("b")], folders: [], organizations: [], collections: [], syncedAt: Date())
        let generation = await vault.sessionGeneration
        let beforeDownload = await vault.localMutationCount
        try await vault.deleteItem(id: "a")                  // the user's edit, mid-sync
        do {
            try await vault.populate(items: [Self.note("a"), Self.note("b")], folders: [], organizations: [], collections: [],
                                     syncedAt: Date(), expectedGeneration: generation, expectedMutations: beforeDownload)
            XCTFail("the older download must be refused")
        } catch SyncError.localChangesDuringSync {}
        let ids = try await vault.itemsSnapshot().items.map(\.id)
        XCTAssertFalse(ids.contains("a"), "the delete stays")
        let now = await vault.localMutationCount
        try await vault.populate(items: [Self.note("b")], folders: [], organizations: [], collections: [],
                                 syncedAt: Date(), expectedGeneration: generation, expectedMutations: now)
        let after = try await vault.itemsSnapshot().items.map(\.id)
        XCTAssertEqual(after, ["b"], "a sync that saw the delete is installed")
    }

    func testEveryItemsChangeBumpsTheRevision() async throws {
        let vault = VaultRepositoryImpl(apiClient: MockVaultPassAPIClient(), crypto: MockVaultPassCryptoService())
        var last = await vault.itemsRevision
        func changed(_ step: String, file: StaticString = #filePath, line: UInt = #line) async throws {
            let snapshot = try await vault.itemsSnapshot()
            XCTAssertGreaterThan(snapshot.revision, last, step, file: file, line: line)
            last = snapshot.revision
        }

        await vault.populate(items: [Self.note("a"), Self.note("b")], folders: [], organizations: [], collections: [], syncedAt: Date())
        try await changed("populate")
        let unchanged = try await vault.itemsSnapshot()
        XCTAssertEqual(unchanged.revision, last, "Reading changes nothing")
        XCTAssertEqual(unchanged.items.map(\.id).sorted(), ["a", "b"])

        await vault.updateAttachments([], for: "a")
        try await changed("attachments")
        try await vault.deleteItem(id: "a")
        try await changed("delete")
        do {
            let v0 = try await vault.itemsSnapshot().items.map(\.id)
            XCTAssertEqual(v0, ["b"])
        }
        try await vault.restoreItem(id: "a")
        try await changed("restore")
        await vault.populate(items: [Self.note("c")], folders: [], organizations: [], collections: [], syncedAt: Date())
        try await changed("sync")
        await vault.clearVault()
        try await changed("lock")
        do {
            let v0 = try await vault.itemsSnapshot().items.isEmpty
            XCTAssertTrue(v0)
        }
    }

    @MainActor
    func testMockBumpsTheRevisionToo() async throws {
        let vault = MockVaultRepository()
        let before = try await vault.itemsSnapshot().revision
        vault.populate(items: [Self.note("a")], folders: [], organizations: [], collections: [], syncedAt: Date())
        let after = try await vault.itemsSnapshot()
        XCTAssertGreaterThan(after.revision, before)
        XCTAssertEqual(after.items.map(\.id), ["a"])
    }

    private func summaries() throws -> Data {
        try JSONSerialization.data(withJSONObject: ["version": 1, "action": "summaries", "kind": "login", "origin": "https://shop.test",
                                                    "topOrigin": "https://shop.test", "confirmHTTP": false, "confirmFrame": false,
                                                    "tabID": 7, "frameID": 0] as [String: Any])
    }

    func testUnchangedRevisionSkipsTheFingerprint() async throws {
        let session = SafariFillSession()
        let items = [Self.login("shop", host: "shop.test"), Self.login("other", host: "other.test")]
        _ = try await session.handle(summaries(), peerTrusted: true, generation: 1, items: items, revision: 4)
        _ = try await session.handle(summaries(), peerTrusted: true, generation: 1, items: items, revision: 4)
        _ = try await session.handlePending(summaries(), peerTrusted: true, generation: 1,
                                            revisioned: { (items: items, revision: 4) }, currentGeneration: { 1 })
        var taken = await session.fingerprintsTaken
        XCTAssertEqual(taken, 1, "One pass over the vault for one revision")

        _ = try await session.handle(summaries(), peerTrusted: true, generation: 1, items: items, revision: 5)
        taken = await session.fingerprintsTaken
        XCTAssertEqual(taken, 2, "A new revision is looked at again")

        // Without a revision every request takes the fingerprint, as before.
        _ = try await session.handle(summaries(), peerTrusted: true, generation: 1, items: items)
        _ = try await session.handle(summaries(), peerTrusted: true, generation: 1, items: items)
        taken = await session.fingerprintsTaken
        XCTAssertEqual(taken, 4)
    }

    func testSameTimestampEditInvalidatesOldSiteWithAndWithoutRevision() async throws {
        let original = Self.login("login", host: "shop.test")
        let edited = Self.login("login", host: "other.test")
        for revisioned in [true, false] {
            let session = SafariFillSession()
            _ = try await session.handle(summaries(), peerTrusted: true, generation: 1, items: [original], revision: revisioned ? 1 : nil)
            let reply = try await session.handle(summaries(), peerTrusted: true, generation: 1, items: [edited], revision: revisioned ? 2 : nil)
            let rows = try XCTUnwrap((JSONSerialization.jsonObject(with: reply) as? [String: Any])?["items"] as? [[String: Any]])
            XCTAssertTrue(rows.isEmpty)
        }
    }

    func testMovedLoginInvalidatesContextAndArchivedLoginLeavesIndex() async {
        let item = Self.login("login", host: "shop.test")
        func moved(archived: Bool) -> VaultItem {
            VaultItem(id: item.id, name: item.name, isFavorite: false, isDeleted: false, creationDate: item.creationDate,
                      revisionDate: item.revisionDate, content: item.content, folderId: "new", collectionIds: ["team"],
                      archivedDate: archived ? .now : nil)
        }
        let session = SafariFillSession()
        let first = await session.index(for: [item])
        let next = await session.index(for: [moved(archived: false)])
        XCTAssertNotEqual(first.fingerprint, next.fingerprint)
        let archived = moved(archived: true)
        let last = await session.index(for: [archived])
        XCTAssertNil(last.item(item.id, in: [archived]))
    }

    func testAListedLoginStillMatchesWithAKnownRevision() async throws {
        let session = SafariFillSession()
        let items = [Self.login("shop", host: "shop.test")]
        _ = try await session.handle(summaries(), peerTrusted: true, generation: 1, items: items, revision: 9)
        let again = try await session.handle(summaries(), peerTrusted: true, generation: 1, items: items, revision: 9)
        let rows = try XCTUnwrap((JSONSerialization.jsonObject(with: again) as? [String: Any])?["items"] as? [[String: Any]])
        XCTAssertEqual(rows.compactMap { $0["id"] as? String }, ["shop"])
    }
}
