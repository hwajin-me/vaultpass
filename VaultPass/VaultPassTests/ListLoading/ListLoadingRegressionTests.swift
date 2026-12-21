import Combine
import XCTest
@testable import VaultPass

@MainActor
final class ListLoadingRegressionTests: XCTestCase {
    private func fixture() async -> (MockVaultRepository, VaultBrowserViewModel, [VaultItem]) {
        let items = (0..<200).map { index in
            VaultItem(id: "\(index)", name: "Item \(index)", isFavorite: false,
                      isDeleted: false, creationDate: .now, revisionDate: .now,
                      content: .secureNote(SecureNoteContent(notes: nil, customFields: [])))
        }
        let vault = MockVaultRepository()
        await vault.populate(items: items, folders: [], organizations: [], collections: [], syncedAt: .now)
        let timestamp = MockSyncTimestampRepository(storedDate: nil)
        let sut = VaultBrowserViewModel(
            vault: vault, search: ActivePaneSearch(vault: vault),
            delete: StubDeleteUseCase(vault: vault), permanentDelete: StubPermanentDeleteUseCase(),
            restore: StubRestoreUseCase(), createFolder: StubCreateFolder(),
            renameFolder: StubRenameFolder(), deleteFolder: StubDeleteFolder(), moveItem: StubMoveItem(),
            createCollection: StubCreateCollection(), renameCollection: StubRenameCollection(),
            deleteCollection: StubDeleteCollection(), syncTimestamp: timestamp,
            getLastSyncDate: GetLastSyncDateUseCaseImpl(repository: timestamp))
        await sut.metadataRefresh?.value
        await sut.searchTask?.value
        await sut.listTask?.value
        // Reload after metadata has established the current content revision.
        sut.refreshItems()
        await sut.searchTask?.value
        await sut.listTask?.value
        sut.isReadOnly = false
        sut.listOptions = ItemListOptions()
        return (vault, sut, items)
    }

    private func select(_ pane: SidebarSelection, in sut: VaultBrowserViewModel) async {
        let generation = sut.searchGeneration
        sut.sidebarSelection = pane
        let waitLimit1 = ContinuousClock.now.advanced(by: .seconds(5))  // Time-bounded: a regression fails below instead of hanging.
        while sut.searchGeneration == generation, ContinuousClock.now < waitLimit1 { await Task.yield() }
        guard !(sut.searchGeneration == generation) else { return XCTFail("Timed out waiting for the operation under test") }
    }

    private func finish(_ sut: VaultBrowserViewModel) async {
        await sut.searchTask?.value
        await sut.listTask?.value
    }

    func testPaneRoundTripAfterMutationsRejectsStaleRows() async {
        // Run the same pane lifecycle for each mutation that changes list membership or rows.
        for mutation in ["delete", "favorite", "move", "archive"] {
            let (vault, sut, items) = await fixture()
            sut.refreshItems()
            await finish(sut)
            await select(.favorites, in: sut)
            await finish(sut)
            var changed = items
            switch mutation {
            case "delete": changed[0] = items[0].with(isDeleted: true)
            case "favorite": changed[0] = items[0].with(isFavorite: true)
            case "move": changed[0] = items[0].with(folderId: .some("moved"))
            default: changed[0] = items[0].with(archivedDate: .some(.now))
            }
            await vault.populate(items: changed, folders: [], organizations: [], collections: [], syncedAt: .now)
            sut.refreshCounts()
            await sut.metadataRefresh?.value
            await select(.allItems, in: sut)
            XCTAssertNotEqual(sut.list.pane, .allItems, mutation)
            await finish(sut)
            if mutation == "delete" || mutation == "archive" {
                XCTAssertNil(sut.list.item(id: items[0].id), mutation)
            } else {
                XCTAssertEqual(sut.list.item(id: items[0].id), changed[0], mutation)
            }
            sut.clear()
        }
    }

    func testBuildFromOlderSearchCannotCacheAsCurrentRevision() async {
        let (_, sut, items) = await fixture()
        let searchRevision = sut.vaultContentRevision
        sut.listSource = ItemListInput.Source(items: items, pane: .allItems)
        sut.listSourceRevision = searchRevision
        sut.vaultContentRevision &+= 1
        sut.rebuildListSections()
        await finish(sut)
        XCTAssertNil(sut.paneCache.snapshot(for: .allItems, options: sut.listOptions, revision: sut.vaultContentRevision))
        sut.clear()
    }

    func testPaneCacheResetClearsConfigurationAndAdvancesGeneration() {
        var cache = ItemListPaneCache()
        cache.configure(collections: [], organizations: [], revision: 42)
        let previous = cache.generation
        cache.reset()
        XCTAssertEqual(cache.generation, previous + 1)
        let resetGeneration = cache.generation
        cache.configure(collections: [], organizations: [], revision: -1)
        XCTAssertEqual(cache.generation, resetGeneration)
    }

    func testClearEmptiesPaneCache() async {
        let (_, sut, _) = await fixture()
        sut.refreshItems()
        await finish(sut)
        XCTAssertNotNil(sut.paneCache.snapshot(for: .allItems, options: sut.listOptions, revision: sut.vaultContentRevision))
        sut.clear()
        XCTAssertNil(sut.paneCache.snapshot(for: .allItems, options: sut.listOptions, revision: sut.vaultContentRevision))
    }

    func testRefreshKeepsInFlightBuildForUnchangedSource() async {
        let (_, sut, items) = await fixture()
        sut.listSource = ItemListInput.Source(items: items, pane: .allItems)
        sut.rebuildListSections()
        let generation = sut.listGeneration
        XCTAssertNotNil(sut.listTask)
        sut.refreshItems()
        await sut.searchTask?.value
        XCTAssertEqual(sut.listGeneration, generation)
        await finish(sut)
        XCTAssertEqual(Set(sut.list.items.map(\.id)), Set(items.map(\.id)))
        XCTAssertFalse(sut.list.isPartial)
        XCTAssertNil(sut.listTask)
        sut.clear()
    }

    func testPaneRoundTripPublishesCachedListImmediately() async {
        let (_, sut, items) = await fixture()
        sut.refreshItems()
        await finish(sut)
        await select(.favorites, in: sut)
        await finish(sut)
        await select(.allItems, in: sut)
        XCTAssertEqual(sut.list.pane, .allItems)
        XCTAssertEqual(Set(sut.list.items.map(\.id)), Set(items.map(\.id)))
        await finish(sut)
        sut.clear()
    }

    func testDeleteInOtherPaneRejectsCachedRows() async {
        let (_, sut, items) = await fixture()
        sut.refreshItems()
        await finish(sut)
        await select(.favorites, in: sut)
        await finish(sut)
        await sut.performSoftDelete(id: items[0].id)
        await finish(sut)
        var publications: [ItemListSnapshot] = []
        let observation = sut.$list.dropFirst().sink { publications.append($0) }
        await select(.allItems, in: sut)
        await finish(sut)
        XCTAssertFalse(publications.isEmpty)
        XCTAssertTrue(publications.allSatisfy { $0.item(id: items[0].id) == nil })
        observation.cancel()
        sut.clear()
    }

    func testDeleteThenRefreshDoesNotRepublishDeletedRow() async {
        let (_, sut, items) = await fixture()
        sut.listSource = ItemListInput.Source(items: items, pane: .allItems)
        sut.rebuildListSections()
        await finish(sut)
        sut.itemSelection = items[0]
        var publications: [ItemListSnapshot] = []
        let observation = sut.$list.dropFirst().sink { publications.append($0) }
        await sut.performSoftDelete(id: items[0].id)
        await finish(sut)
        XCTAssertFalse(publications.isEmpty)
        XCTAssertTrue(publications.allSatisfy { $0.item(id: items[0].id) == nil })
        XCTAssertNil(sut.list.item(id: items[0].id))
        XCTAssertNil(sut.listTask)
        observation.cancel()
        sut.clear()
    }

    #if os(macOS)
    func testSwitchingPanesPublishesOnlyCompleteRows() async {
        let (_, sut, items) = await fixture()
        await finish(sut)
        var publications: [ItemListSnapshot] = []
        let observation = sut.$list.dropFirst().sink { publications.append($0) }
        sut.listSource = ItemListInput.Source(items: items, pane: .favorites)
        sut.rebuildListSections()
        await finish(sut)
        XCTAssertEqual(publications.map(\.pane), [.favorites])
        XCTAssertFalse(sut.list.isPartial)
        XCTAssertEqual(sut.list.items.count, items.count)
        observation.cancel()
        sut.clear()
    }
    #endif

    func testSamePaneRebuildNeverPublishesShorterPreview() async {
        let (_, sut, items) = await fixture()
        sut.listSource = ItemListInput.Source(items: items, pane: .allItems)
        sut.rebuildListSections()
        await finish(sut)
        sut.selectedItemIDs = [items.last!.id]
        var publications: [ItemListSnapshot] = []
        let observation = sut.$list.dropFirst().sink { publications.append($0) }
        sut.rebuildListSections()
        await finish(sut)
        // Nothing changed, so the full list on screen stays published as it is; a shorter
        // preview must never replace it either.
        XCTAssertTrue(publications.allSatisfy { !$0.isPartial && $0.items.count == items.count })
        XCTAssertEqual(sut.list.items.count, items.count)
        XCTAssertEqual(sut.selectedItemIDs, [items.last!.id])
        XCTAssertNotNil(sut.item(withID: items.last!.id))
        observation.cancel()
        sut.clear()
    }
}

private final class StubDeleteUseCase: DeleteVaultItemUseCase {
    let vault: MockVaultRepository
    init(vault: MockVaultRepository) { self.vault = vault }
    func execute(id: String) async throws { try await vault.deleteItem(id: id) }
}

private final class StubPermanentDeleteUseCase: PermanentDeleteVaultItemUseCase {
    func execute(id: String) async throws {}
}

private final class StubRestoreUseCase: RestoreVaultItemUseCase {
    func execute(id: String) async throws {}
}

private struct StubCreateFolder: CreateFolderUseCase {
    func execute(name: String) async throws -> Folder { Folder(id: "stub", name: name) }
}
private struct StubRenameFolder: RenameFolderUseCase {
    func execute(id: String, name: String) async throws -> Folder { Folder(id: id, name: name) }
}
private struct StubDeleteFolder: DeleteFolderUseCase {
    func execute(id: String) async throws {}
}
private struct StubMoveItem: MoveItemToFolderUseCase {
    func execute(itemId: String, folderId: String?) async throws {}
    func execute(itemIds: [String], folderId: String?) async throws {}
}
private struct StubCreateCollection: CreateCollectionUseCase {
    func execute(name: String, organizationId: String) async throws -> OrgCollection {
        OrgCollection(id: "stub", organizationId: organizationId, name: name)
    }
}
private struct StubRenameCollection: RenameCollectionUseCase {
    func execute(collectionId: String, name: String, organizationId: String) async throws -> OrgCollection {
        OrgCollection(id: collectionId, organizationId: organizationId, name: name)
    }
}
private struct StubDeleteCollection: DeleteCollectionUseCase {
    func execute(collectionId: String, organizationId: String) async throws {}
}


/// Match the real repository's active-pane membership; the shared mock's allItems includes Trash.
private final class ActivePaneSearch: SearchVaultUseCase {
    let vault: MockVaultRepository
    init(vault: MockVaultRepository) { self.vault = vault }

    func execute(query: String, in selection: SidebarSelection) async throws -> [VaultItem] {
        let items = try await vault.searchItems(query: query, in: selection)
        switch selection {
        case .trash: return items.filter(\.isDeleted)
        case .archive: return items.filter { !$0.isDeleted && $0.isArchived }
        default: return items.filter { !$0.isDeleted && !$0.isArchived }
        }
    }
}
