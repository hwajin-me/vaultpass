import SwiftUI
import Combine
import XCTest
@testable import VaultPass

@MainActor
final class VaultBrowserViewModelGlobalSearchTests: XCTestCase {

    private var vault: MockVaultRepository!
    private var sut: VaultBrowserViewModel!

    private let sampleLogin = VaultItem(
        id: "1", name: "GitHub", isFavorite: false, isDeleted: false,
        creationDate: .now, revisionDate: .now,
        content: .login(LoginContent(username: "alice", password: nil, uris: [], totp: nil, notes: nil, customFields: []))
    )
    private let sampleCard = VaultItem(
        id: "2", name: "Visa", isFavorite: false, isDeleted: false,
        creationDate: .now, revisionDate: .now,
        content: .card(CardContent(cardholderName: "Alice", brand: nil, number: "4111111111111111", expMonth: nil, expYear: nil, code: nil, notes: nil, customFields: []))
    )

    func testSelectionDoesNotRepublishIdleVerificationState() {
        sut.metadataItems = [sampleLogin, sampleCard]
        var changes = 0
        let subscription = sut.objectWillChange.sink { changes += 1 }
        defer { subscription.cancel() }
        sut.selectedItemIDs = [sampleLogin.id]
        XCTAssertEqual(changes, 3, "Only the selection, detail and recent items changed")
        sut.requestVerification(sampleLogin)
        sut.verificationError = "Fixture"
        sut.verifiedItemID = sampleLogin.id
        sut.selectedItemIDs = [sampleCard.id]
        XCTAssertNil(sut.verificationItem)
        XCTAssertNil(sut.verificationError)
        XCTAssertNil(sut.verifiedItemID)
    }

    #if os(macOS)
    func testSelectionPosition() async throws {
        let items = (0..<1000).map { i in
            VaultItem(id: "row-\(i)", name: String(format: "Service %04d", i),
                      isFavorite: false, isDeleted: false, creationDate: .now, revisionDate: .now,
                      content: i.isMultiple(of: 2) ? sampleLogin.content : sampleCard.content)
        }
        await vault.populate(items: items, folders: [], organizations: [], collections: [], syncedAt: .now)
        sut.refreshCounts()
        sut.refreshItems()
        await wait("fixture loaded") {
            self.sut.metadataByID.count == items.count && self.sut.list.rowsByID.count == items.count
                && !self.sut.list.isPartial
        }
        let browser = VaultBrowserView(viewModel: sut, faviconLoader: FaviconLoader(),
            makeEditViewModel: { _ in fatalError("Unexpected edit") },
            makeCreateViewModel: { _, _, _ in fatalError("Unexpected create") })
            .environment(OptionKeyMonitor())
        let host = NSHostingView(rootView: browser)
        host.frame = NSRect(x: 0, y: 0, width: 1200, height: 760)
        let window = NSWindow(contentRect: host.frame, styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.contentView = host
        defer { window.contentView = nil }
        func tables(_ view: NSView) -> [NSTableView] {
            if let table = view as? NSTableView { return [table] }
            return view.subviews.flatMap { tables($0) }
        }
        host.layoutSubtreeIfNeeded()
        await wait("table mounted") {
            host.layoutSubtreeIfNeeded()
            return tables(host).contains { $0.numberOfRows >= items.count }
        }
        host.layoutSubtreeIfNeeded()
        let table = try XCTUnwrap(tables(host).first { $0.numberOfRows >= items.count })
        // The fixture has one group. Account for native group rows before its first item.
        let rows = try XCTUnwrap(sut.list.sections.first?.rows)
        XCTAssertEqual(rows.count, items.count)
        let leadingRows = table.numberOfRows - rows.count
        table.scrollRowToVisible(510)
        try await Task.sleep(for: .milliseconds(150))
        for offset in [2, 5, 3, 6, 4] {
            let row = table.rows(in: table.visibleRect).location + offset
            func position() -> CGFloat { table.convert(table.rect(ofRow: row), to: host).minY }
            let before = position()
            let start = ContinuousClock.now
            let index = row - leadingRows
            XCTAssertTrue(rows.indices.contains(index))
            guard rows.indices.contains(index) else { return }
            let id = rows[index].id
            sut.selectedItemIDs = [id]
            XCTAssertEqual(sut.itemSelection?.id, id)
            host.layoutSubtreeIfNeeded()
            let elapsed = start.duration(to: .now)
            XCTAssertEqual(position(), before, accuracy: 1)
            try await Task.sleep(for: .milliseconds(120))
            host.layoutSubtreeIfNeeded()
            XCTContext.runActivity(named: "POSITION row \(row), shift \(position() - before) pt, layout \(elapsed)") { _ in }
            XCTAssertEqual(sut.itemSelection?.id, id)
            XCTAssertEqual(table.selectedRow, row)
            XCTAssertEqual(position(), before, accuracy: 1)
        }
    }
    #endif

    override func setUp() async throws {
        try await super.setUp()
        vault = MockVaultRepository()
        await vault.populate(items: [sampleLogin, sampleCard], folders: [], organizations: [], collections: [], syncedAt: .now)
        let syncRepo = MockSyncTimestampRepository(storedDate: nil)
        sut = VaultBrowserViewModel(
            vault:           vault,
            search:          RepositorySearchVaultUseCase(vault: vault),
            delete:          StubDeleteUseCase(),
            permanentDelete: StubPermanentDeleteUseCase(),
            restore:         StubRestoreUseCase(),
            createFolder:     StubCreateFolder(),
            renameFolder:     StubRenameFolder(),
            deleteFolder:     StubDeleteFolder(),
            moveItem:         StubMoveItem(),
            createCollection: StubCreateCollection(),
            renameCollection: StubRenameCollection(),
            deleteCollection: StubDeleteCollection(),
            syncTimestamp:    syncRepo,
            getLastSyncDate:  GetLastSyncDateUseCaseImpl(repository: syncRepo)
        )
    }

    func testSettledQuerySkipsDuplicateSubmitAndKeepsConcealedInputPrivate() {
        sut.activateGlobalSearch()
        sut.includeConcealedInSearch = true
        sut.applySettledQuery("private-term")
        let generation = sut.searchGeneration
        sut.applySettledQuery("private-term")
        XCTAssertEqual(sut.searchGeneration, generation)
        sut.includeConcealedInSearch = false
        sut.rememberSearch()
        XCTAssertTrue(sut.searchHistory.isEmpty)
        sut.applySettledQuery("")
        sut.applySettledQuery("public-term")
        sut.rememberSearch()
        XCTAssertEqual(sut.searchHistory, ["public-term"])
    }

    func testRestoredConcealedSearchStaysPrivateUntilCleared() {
        sut.activateGlobalSearch()
        sut.includeConcealedInSearch = true
        sut.applySettledQuery("private-term")
        sut.includeConcealedInSearch = false
        sut.deactivateGlobalSearch(restoreSelection: false)
        XCTAssertEqual(sut.searchQuery, "")
        sut.activateGlobalSearch()
        sut.applySettledQuery("private-term", excludeFromHistory: true)
        sut.rememberSearch()
        XCTAssertTrue(sut.searchHistory.isEmpty)
        sut.applySettledQuery("")
        sut.applySettledQuery("public-term")
        sut.rememberSearch()
        XCTAssertEqual(sut.searchHistory, ["public-term"])
    }

    func testHiddenFieldQueryRemainsExcludedWhenSwitchIsTurnedOff() {
        sut.includeConcealedInSearch = true
        sut.searchQuery = "concealed-example"
        sut.includeConcealedInSearch = false
        sut.rememberSearch()
        XCTAssertTrue(sut.searchHistory.isEmpty)
        sut.searchQuery = ""
        sut.searchQuery = "public"
        sut.rememberSearch()
        XCTAssertEqual(sut.searchHistory, ["public"])
    }

    func testHistoryThroughViewModelLockUnlockAndRemoval() async {
        let store = InMemorySettingsStore()
        let crypto = VaultPassCryptoServiceImpl()
        await crypto.unlockWith(keys: CryptoKeys(encryptionKey: Data(repeating: 1, count: 32),
                                                macKey: Data(repeating: 2, count: 32)))
        let history = CloudHistoryRepository(store: store, defaults: InMemoryDefaults(), crypto: crypto)
        let account = Account(userId: "sample", email: "", name: nil,
                              serverEnvironment: ServerEnvironment(base: URL(string: "https://example.test")!))
        sut.bindHistory(history)
        history.setEnabled(true)
        history.open(account)
        sut.searchQuery = "query"
        sut.rememberSearch()
        sut.itemSelection = sampleLogin
        sut.recordUse(sampleCard.id)
        await history.waitUntilReady()
        sut.clear()
        XCTAssertTrue(sut.viewedIDs.isEmpty && sut.searchHistory.isEmpty && sut.recentItemIDs.isEmpty)
        history.open(account)
        await history.waitUntilReady()
        XCTAssertEqual(sut.viewedIDs, [sampleLogin.id])
        XCTAssertEqual(sut.recentItemIDs, [sampleCard.id])
        XCTAssertEqual(sut.searchHistory, ["query"])
        sut.removeSearch("query")
        sut.removeViewed(sampleLogin.id)
        sut.clear()
        history.open(account)
        await history.waitUntilReady()
        XCTAssertTrue(sut.viewedIDs.isEmpty && sut.searchHistory.isEmpty)
        XCTAssertEqual(sut.recentItemIDs, [sampleCard.id])
        sut.recordUse(sampleLogin.id)
        sut.removeRecentlyUsed(sampleCard.id)
        sut.clear()
        history.open(account)
        await history.waitUntilReady()
        XCTAssertEqual(sut.recentItemIDs, [sampleLogin.id])
        sut.searchQuery = "clear-me"
        sut.rememberSearch()
        sut.itemSelection = sampleCard
        sut.clearActivityHistory()
        sut.clear()
        history.open(account)
        await history.waitUntilReady()
        XCTAssertTrue(sut.recentItemIDs.isEmpty && sut.viewedIDs.isEmpty && sut.searchHistory.isEmpty)
    }

    func testUsedRemovalAndHistoryClearKeepVaultItemsWithoutSync() {
        sut.metadataItems = [sampleLogin, sampleCard]
        sut.viewedIDs = [sampleCard.id]
        sut.searchHistory = ["test"]
        sut.recordUse(sampleLogin.id)
        sut.removeRecentlyUsed(sampleLogin.id)
        XCTAssertTrue(sut.recentItemIDs.isEmpty)
        XCTAssertEqual(sut.viewedIDs, [sampleCard.id])
        XCTAssertEqual(sut.searchHistory, ["test"])
        sut.recordUse(sampleCard.id)
        sut.clearActivityHistory()
        XCTAssertTrue(sut.recentItemIDs.isEmpty && sut.viewedIDs.isEmpty && sut.searchHistory.isEmpty)
        XCTAssertEqual(sut.metadataItems.map(\.id), [sampleLogin.id, sampleCard.id])
    }

    func testClearDropsUnlockedStateAndCancelsPendingSearch() async {
        sut.itemSelection = sampleLogin
        sut.metadataItems = [sampleLogin, sampleCard]
        sut.activateGlobalSearch()
        sut.searchQuery = "GitHub"
        sut.refreshItems()
        sut.clear()
        for _ in 0..<10 { await Task.yield() }
        XCTAssertTrue(sut.displayedItems.isEmpty)
        XCTAssertNil(sut.itemSelection)
        XCTAssertTrue(sut.metadataItems.isEmpty)
        XCTAssertTrue(sut.sends.isEmpty)
        XCTAssertTrue(sut.searchQuery.isEmpty)
        XCTAssertFalse(sut.isGlobalSearch)
    }

    // MARK: - 1.1 activateGlobalSearch stores previous selection and sets flag

    func testActivateGlobalSearch_storesPreviousSelectionAndSetsFlag() {
        sut.sidebarSelection = .type(.login)
        sut.activateGlobalSearch()

        XCTAssertTrue(sut.isGlobalSearch)
        XCTAssertEqual(sut.previousSelection, .type(.login))
    }

    // MARK: - 1.2 deactivateGlobalSearch restores selection, clears query, resets flag

    func testDeactivateGlobalSearch_restoresSelectionAndClearsState() {
        sut.sidebarSelection = .favorites
        sut.activateGlobalSearch()
        sut.searchQuery = "test"

        sut.deactivateGlobalSearch()

        XCTAssertFalse(sut.isGlobalSearch)
        XCTAssertEqual(sut.searchQuery, "")
        XCTAssertEqual(sut.sidebarSelection, .favorites)
    }

    // MARK: - 1.3 search passes .allItems when isGlobalSearch is true

    func testFailedSearchCanRetryTheSameQuery() async {
        sut.activateGlobalSearch()
        vault.searchError = URLError(.timedOut)
        sut.searchQuery = "GitHub"
        sut.refreshItems()
        await sut.searchTask?.value
        XCTAssertTrue(sut.searchFailed)
        vault.searchError = nil
        sut.refreshItems()
        await sut.searchTask?.value
        await sut.listTask?.value
        XCTAssertFalse(sut.searchFailed)
        XCTAssertEqual(sut.list.items.map(\.id), ["1"])
    }

    func testGlobalSearch_searchesAllItems() async throws {
        sut.sidebarSelection = .type(.login)
        sut.activateGlobalSearch()
        sut.searchQuery = "Visa"

        // The search runs off the main actor, so wait for its result, not for a number of turns.
        for _ in 0..<200 where !sut.displayedItems.contains(where: { $0.name == "Visa" }) {
            try await Task.sleep(for: .milliseconds(10))
        }

        // Visa is a Card, not a Login — should still appear in global search
        XCTAssertTrue(sut.displayedItems.contains(where: { $0.name == "Visa" }))
    }

    // MARK: - 1.4 sidebar selection change deactivates global search

    func testSidebarSelectionChange_deactivatesGlobalSearch() {
        sut.activateGlobalSearch()
        XCTAssertTrue(sut.isGlobalSearch)

        sut.sidebarSelection = .type(.card)

        XCTAssertFalse(sut.isGlobalSearch)
    }

    // MARK: - 1.5 escape/clear deactivates global search and restores selection

    func testDeactivateGlobalSearch_afterEscape_restoresSelection() {
        sut.sidebarSelection = .type(.identity)
        sut.activateGlobalSearch()
        sut.searchQuery = "something"

        // Simulate escape/clear
        sut.deactivateGlobalSearch()

        XCTAssertFalse(sut.isGlobalSearch)
        XCTAssertEqual(sut.sidebarSelection, .type(.identity))
        XCTAssertEqual(sut.searchQuery, "")
    }
}

// MARK: - Stub use cases (minimal, no-op)

private final class StubDeleteUseCase: DeleteVaultItemUseCase {
    func execute(id: String) async throws {}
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

// MARK: - Selection, recents, duplicate and copy feedback (native-ui-rebuild)

extension VaultBrowserViewModelGlobalSearchTests {

    func testOneSelectedIDDrivesTheDetailItem() {
        sut.metadataItems = [sampleLogin, sampleCard]
        sut.selectedItemIDs = ["2"]
        XCTAssertEqual(sut.itemSelection?.id, "2")
    }

    func testSeveralSelectedIDsClearTheDetailItemButKeepTheSelection() {
        sut.metadataItems = [sampleLogin, sampleCard]
        sut.itemSelection = sampleLogin
        sut.selectedItemIDs = ["1", "2"]
        XCTAssertNil(sut.itemSelection)
        XCTAssertEqual(sut.selectedItemIDs, ["1", "2"])
    }

    func testSelectingAnItemElsewhereUpdatesTheListSelection() {
        sut.itemSelection = sampleCard
        XCTAssertEqual(sut.selectedItemIDs, ["2"])
        sut.itemSelection = nil
        XCTAssertTrue(sut.selectedItemIDs.isEmpty)
    }

    func testRecentItemsKeepOnlyExistingItemsMostRecentFirst() {
        sut.metadataItems = [sampleLogin, sampleCard]
        sut.recordUse("1")
        sut.recordUse("missing")
        sut.recordUse("2")
        sut.recordUse("1")
        XCTAssertEqual(sut.recentItemIDs, ["1", "2", "missing"])
        XCTAssertEqual(sut.recentItems.map(\.id), ["1", "2"])
    }

    func testRecentItemsAreForgottenWhenTheVaultLocks() async {
        sut.recordUse("1")
        NotificationCenter.default.post(name: .vaultDidLock, object: nil)
        for _ in 0..<50 where !sut.recentItemIDs.isEmpty { try? await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(sut.recentItemIDs.isEmpty)
    }

    #if os(macOS)
    func testSidebarTreesRebuildPerOrganizationAndClearOnLock() {
        sut.folders = [Folder(id: "f", name: "Work/Travel")]
        sut.collections = [OrgCollection(id: "a", organizationId: "one", name: "Team/Docs"),
                           OrgCollection(id: "b", organizationId: "two", name: "Team/Apps")]
        XCTAssertEqual(sut.sidebarFolders.first?.children.first?.name, "Travel")
        XCTAssertEqual(sut.sidebarCollections["one"]?.first?.children.first?.name, "Docs")
        XCTAssertEqual(sut.sidebarCollections["two"]?.first?.children.first?.name, "Apps")
        sut.folders = [Folder(id: "f", name: "Home")]
        XCTAssertEqual(sut.sidebarFolders.first?.name, "Home")
        sut.clear()
        XCTAssertTrue(sut.sidebarCollections.isEmpty)
        XCTAssertTrue(sut.sidebarFolders.isEmpty)
    }
    #endif

    func testEditIntentOnlyOpensTheRequestedItemOnce() async {
        await sut.refreshAccessMode()
        sut.itemSelection = sampleLogin
        sut.triggerEdit()
        XCTAssertFalse(sut.consumeEdit(for: sampleCard.id))
        XCTAssertTrue(sut.consumeEdit(for: sampleLogin.id))
        XCTAssertFalse(sut.consumeEdit(for: sampleLogin.id))
        sut.triggerEdit()
        sut.itemSelection = sampleCard
        sut.itemSelection = sampleLogin
        XCTAssertFalse(sut.consumeEdit(for: sampleLogin.id))
    }

    func testRecentItemSurvivesPreviousPaneRefresh() async {
        sut.sidebarSelection = .favorites
        sut.itemSelection = sampleCard
        sut.sidebarSelection = .allItems
        sut.itemSelection = sampleLogin
        for _ in 0..<10 { await Task.yield() }
        XCTAssertEqual(sut.itemSelection?.id, sampleLogin.id)
    }

    func testAutomaticNeighborSelectionDoesNotChangeHistory() {
        sut.itemSelection = sampleLogin
        sut.selectAfterDeletion(sampleCard)
        XCTAssertEqual(sut.viewedIDs, [sampleLogin.id])
    }

    func testCreateFromTrashUsesNoFolderOrCollection() async {
        await sut.refreshAccessMode()
        sut.sidebarSelection = .trash
        sut.createItemType = .login
        XCTAssertEqual(sut.createItemType, .login)
        XCTAssertNil(sut.selectedCollectionId)
        XCTAssertNil(sut.selectedFolderId)
    }

    func testDuplicateOpensTheCreateSheetWithACopy() async {
        await sut.refreshAccessMode()
        XCTAssertFalse(sut.isReadOnly)
        sut.duplicate(sampleLogin)
        XCTAssertEqual(sut.createItemType, .login)
        XCTAssertNotNil(sut.pendingDuplicate)
        XCTAssertNotEqual(sut.pendingDuplicate?.id, sampleLogin.id)
        sut.createItemType = nil
        XCTAssertNil(sut.pendingDuplicate, "closing the sheet drops the copy")
    }

    func testDuplicateIsRefusedWhileReadOnly() {
        sut.markOfflineReadOnly()
        sut.duplicate(sampleLogin)
        XCTAssertNil(sut.createItemType)
        XCTAssertNil(sut.pendingDuplicate)
    }

    func testCopyShowsLabelledFeedbackAndRecordsUse() {
        sut.copy("secret", label: "Password", itemID: "1")
        XCTAssertEqual(sut.copyNotice, "Copied Password")
        XCTAssertEqual(sut.recentItemIDs.first, "1")
        sut.copy("other")
        XCTAssertEqual(sut.copyNotice, "Copied")
    }

    func testListSectionsFollowDisplayedItems() async {
        sut.refreshItems()
        for _ in 0..<50 where sut.listSections.isEmpty { try? await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(sut.listSections.map(\.letter), ["G", "V"])
    }
}

// MARK: - Ranked full-field search

/// Returns ranked results in a fixed order and records whether concealed values were asked for.
private final class RankedSearchStub: RankedSearchVaultUseCase, @unchecked Sendable {
    let results: VaultSearchResults
    /// Returned for an empty query (the whole category).
    let all: [VaultItem]
    private(set) var lastIncludeConcealed: Bool?
    init(results: VaultSearchResults, all: [VaultItem]? = nil) {
        self.results = results
        self.all = all ?? results.items
    }
    func execute(query: String, in selection: SidebarSelection) async throws -> [VaultItem] { results.items }
    func search(_ text: String, in selection: SidebarSelection, includeConcealed: Bool) async throws -> VaultSearchResults {
        lastIncludeConcealed = includeConcealed
        return text.isEmpty ? VaultSearchResults(items: all) : results
    }
}

extension VaultBrowserViewModelGlobalSearchTests {

    private func rankedSUT(_ stub: any SearchVaultUseCase) -> VaultBrowserViewModel {
        let syncRepo = MockSyncTimestampRepository(storedDate: nil)
        return VaultBrowserViewModel(
            vault: vault, search: stub,
            delete: StubDeleteUseCase(), permanentDelete: StubPermanentDeleteUseCase(), restore: StubRestoreUseCase(),
            createFolder: StubCreateFolder(), renameFolder: StubRenameFolder(), deleteFolder: StubDeleteFolder(),
            moveItem: StubMoveItem(), createCollection: StubCreateCollection(), renameCollection: StubRenameCollection(),
            deleteCollection: StubDeleteCollection(), syncTimestamp: syncRepo,
            getLastSyncDate: GetLastSyncDateUseCaseImpl(repository: syncRepo))
    }

    private func settle() async { for _ in 0..<20 { await Task.yield() } }

    func testRankedResultsKeepTheirOrderInOneResultsSection() async {
        let stub = RankedSearchStub(results: VaultSearchResults(
            items: [sampleCard, sampleLogin],
            matches: ["2": VaultSearchMatch(field: nil, inHiddenField: true)]))
        let model = rankedSUT(stub)
        model.searchQuery = "alice"
        model.refreshItems()
        await settle()
        XCTAssertEqual(model.listSections.map(\.letter), [ItemListBuilder.resultsTitle])
        XCTAssertEqual(model.listSections.first?.rows.map(\.id), ["2", "1"], "ranking is not re-sorted by name")
        XCTAssertEqual(model.listSections.first?.rows.first?.matchSummary, "Matched in a hidden field")
        XCTAssertEqual(model.searchResultIDs, ["1", "2"])
        XCTAssertEqual(stub.lastIncludeConcealed, false, "concealed values are off by default")
    }

    func testConcealedSearchIsOptInAndResetOnLock() async {
        let stub = RankedSearchStub(results: VaultSearchResults(items: [sampleLogin]))
        let model = rankedSUT(stub)
        model.searchQuery = "x"
        model.includeConcealedInSearch = true
        await settle()
        XCTAssertEqual(stub.lastIncludeConcealed, true)
        model.clear()
        XCTAssertFalse(model.includeConcealedInSearch)
        XCTAssertTrue(model.searchMatches.isEmpty)
    }

    func testEmptyQueryReturnsToLetterSections() async {
        let model = rankedSUT(RankedSearchStub(results: VaultSearchResults(items: [sampleLogin, sampleCard])))
        model.searchQuery = "a"
        model.refreshItems()
        await settle()
        model.searchQuery = ""
        model.refreshItems()
        await settle()
        XCTAssertNotEqual(model.listSections.map(\.letter), [ItemListBuilder.resultsTitle])
        XCTAssertNil(model.searchResultIDs)
    }
}

// MARK: - Review round: lock, stale snapshots, hidden selection

extension VaultBrowserViewModelGlobalSearchTests {

    func testLockClearsSearchTextWithoutTheView() async {
        sut.searchQuery = "hunter2"
        sut.includeConcealedInSearch = true
        NotificationCenter.default.post(name: .vaultDidLock, object: nil)
        for _ in 0..<20 { await Task.yield() }
        XCTAssertEqual(sut.searchQuery, "", "a secret typed into search must not survive a lock")
        XCTAssertFalse(sut.includeConcealedInSearch)
        XCTAssertTrue(sut.selectedItemIDs.isEmpty)
    }

    func testSingleSelectionLeavingTheListIsDeselected() async {
        let stub = RankedSearchStub(results: VaultSearchResults(items: [sampleCard]), all: [sampleLogin, sampleCard])
        let model = rankedSUT(stub)
        model.refreshItems()
        await settle()
        model.selectedItemIDs = ["1"]
        XCTAssertEqual(model.itemSelection?.id, "1")
        model.searchQuery = "visa"
        model.refreshItems()
        await settle()
        XCTAssertTrue(model.selectedItemIDs.isEmpty, "like Mail and Notes, a hidden item is not kept selected")
        XCTAssertNil(model.itemSelection)
    }

    func testCurrentItemIsNilOnceTheItemIsGone() async {
        sut.metadataItems = [sampleLogin]
        XCTAssertEqual(sut.currentItem(id: "1")?.name, "GitHub")
        sut.metadataItems = []
        XCTAssertNil(sut.currentItem(id: "1"), "actions must not run on a stale snapshot")
    }

    func testSelectionOfADeletedItemIsDropped() async {
        let ghost = VaultItem(id: "gone", name: "Gone", isFavorite: false, isDeleted: false, creationDate: .now, revisionDate: .now,
                              content: .secureNote(SecureNoteContent(notes: "secret", customFields: [])))
        sut.itemSelection = ghost
        sut.refreshItemSelection()
        await settle()
        XCTAssertNil(sut.itemSelection)
    }
}

// MARK: - Large lists are built off the main actor

/// An editable vault: a query matches names, an empty one returns everything.
@MainActor
private final class LargeVaultSearchStub: SearchVaultUseCase {
    var items: [VaultItem]
    init(count: Int) {
        items = (0..<count).map { LargeVaultSearchStub.item("item-\($0)", name: "Service \($0)") }
    }
    static func item(_ id: String, name: String) -> VaultItem {
        VaultItem(id: id, name: name, isFavorite: false, isDeleted: false,
                  creationDate: Date(timeIntervalSince1970: 0), revisionDate: Date(timeIntervalSince1970: 0),
                  content: .secureNote(SecureNoteContent(notes: nil, customFields: [])))
    }
    func execute(query: String, in selection: SidebarSelection) async throws -> [VaultItem] {
        query.isEmpty ? items : items.filter { $0.name.contains(query) }
    }
}

extension VaultBrowserViewModelGlobalSearchTests {

    private static let largeCount = VaultBrowserViewModel.backgroundListThreshold + 100

    private func wait(_ message: String, until condition: () -> Bool) async {
        for _ in 0..<500 where !condition() { try? await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(condition(), message)
    }

    private func loadedLargeSUT() async -> (VaultBrowserViewModel, LargeVaultSearchStub) {
        let stub = LargeVaultSearchStub(count: Self.largeCount)
        let model = rankedSUT(stub)
        await wait("the large list loads") { model.displayedItems.count == Self.largeCount }
        return (model, stub)
    }

    func testLargeListPublishesItemsAndRowsTogetherAndNeverEmpty() async {
        let (model, _) = await loadedLargeSUT()
        var published: [ItemListSnapshot] = []
        let subscription = model.$list.dropFirst().sink { published.append($0) }
        defer { subscription.cancel() }

        model.searchQuery = "Service 1"
        model.refreshItems()
        await wait("the search result is shown") { model.searchResultIDs != nil }
        model.searchQuery = ""
        model.refreshItems()
        await wait("the whole list returns") { model.displayedItems.count == Self.largeCount }

        XCTAssertFalse(published.isEmpty)
        for list in published {
            XCTAssertFalse(list.items.isEmpty, "the old list stays until the new one is ready")
            XCTAssertEqual(Set(list.sections.flatMap(\.rows).map(\.id)), Set(list.items.map(\.id)))
            XCTAssertEqual(list.rowsByID.count, list.items.count)
            XCTAssertEqual(list.indexByID.count, list.items.count)
        }
    }

    func testOnlyTheNewestLargeBuildIsPublished() async {
        let (model, _) = await loadedLargeSUT()
        var published = 0
        let subscription = model.$list.dropFirst().sink { _ in published += 1 }
        defer { subscription.cancel() }

        model.listOptions = ItemListOptions(descending: true)
        model.listOptions = ItemListOptions(sort: .modified)
        model.listOptions = ItemListOptions(filter: .passkey)
        XCTAssertEqual(model.listRowsByID.count, Self.largeCount, "the old list stays until the new one is ready")
        await wait("the last filter wins") { model.listSections.isEmpty }
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(published, 1)
        XCTAssertEqual(model.displayedItems.count, Self.largeCount)
    }

    func testSmallListIsRebuiltAtOnce() async {
        let model = rankedSUT(LargeVaultSearchStub(count: 3))
        await wait("the list loads") { model.displayedItems.count == 3 }
        model.listOptions = ItemListOptions(filter: .passkey)
        XCTAssertTrue(model.listSections.isEmpty)
        model.listOptions = ItemListOptions()
        XCTAssertEqual(model.listRowsByID.count, 3)
    }

    func testLockDuringALargeBuildLeavesNothingBehind() async {
        let (model, _) = await loadedLargeSUT()
        model.listOptions = ItemListOptions(descending: true)
        model.clear()
        try? await Task.sleep(for: .milliseconds(300))
        XCTAssertTrue(model.displayedItems.isEmpty)
        XCTAssertTrue(model.listSections.isEmpty)
        XCTAssertNil(model.list.pane)
    }

    func testFilteredOutSelectionIsDroppedAfterALargeBuild() async {
        let (model, _) = await loadedLargeSUT()
        model.selectedItemIDs = ["item-1"]
        model.listOptions = ItemListOptions(filter: .passkey)
        await wait("the filter applies") { model.listSections.isEmpty }
        XCTAssertTrue(model.selectedItemIDs.isEmpty)
    }

    func testANewItemStaysSelectedWhileAnOlderBuildFinishes() async {
        let (model, stub) = await loadedLargeSUT()
        let created = LargeVaultSearchStub.item("new", name: "New")
        model.listOptions = ItemListOptions(descending: true)
        stub.items.append(created)
        model.itemSelection = created
        model.refreshItems()
        await wait("the new item is listed") { model.listRowsByID["new"] != nil }
        XCTAssertEqual(model.selectedItemIDs, ["new"])
    }

    func testCodesPaneIgnoresTheListFilterAndArrivesWithItsRows() async {
        let model = rankedSUT(LargeVaultSearchStub(count: 3))
        await wait("the list loads") { model.displayedItems.count == 3 }
        model.listOptions = ItemListOptions(filter: .passkey)
        model.sidebarSelection = .verificationCodes
        XCTAssertEqual(model.list.pane, .allItems, "the column changes together with its rows")
        await wait("the codes load") { model.list.pane == .verificationCodes }
        XCTAssertEqual(model.listRowsByID.count, 3)
    }

    func testGlobalSearchFromTrashUsesTheRegularList() async {
        let model = rankedSUT(LargeVaultSearchStub(count: 3))
        model.sidebarSelection = .trash
        await wait("Trash loads") { model.list.pane == .trash }
        model.activateGlobalSearch()
        await wait("global results load") { model.list.pane == .allItems }
        XCTAssertEqual(model.sidebarSelection, .trash)
    }
}

// MARK: - Sidebar tags and hidden categories

extension VaultBrowserViewModelGlobalSearchTests {

    private func tagged(_ id: String, _ tags: String?) -> VaultItem {
        let fields = tags.map { [CustomField(name: "Tags", value: $0, type: .text, linkedId: nil)] } ?? []
        return VaultItem(id: id, name: id, isFavorite: false, isDeleted: false,
                         creationDate: Date(timeIntervalSince1970: 0), revisionDate: Date(timeIntervalSince1970: 0),
                         content: .secureNote(SecureNoteContent(notes: nil, customFields: fields)))
    }

    private func taggedSUT() async -> (VaultBrowserViewModel, [VaultItem]) {
        let items = [tagged("a", "Work"), tagged("b", "Work/Clients"), tagged("c", "Home"), tagged("d", nil)]
        // The model loads the vault list (and so the tags) itself when it starts.
        await vault.populate(items: items, folders: [], organizations: [], collections: [], syncedAt: .now)
        let stub = LargeVaultSearchStub(count: 0)
        stub.items = items
        let model = rankedSUT(stub)
        await wait("the tag tree is built") { !model.tagTree.isEmpty }
        return (model, items)
    }

    func testTagTreeIsBuiltFromTheVaultList() async {
        let (model, _) = await taggedSUT()
        XCTAssertEqual(model.tagTree.map(\.path), ["Home", "Work"])
        XCTAssertEqual(model.tagTree.last?.count, 2)
        XCTAssertEqual(model.tagTree.last?.children.map(\.path), ["Work/Clients"])
    }

    func testSelectingATagListsItsItemsAndNestedOnes() async {
        let (model, _) = await taggedSUT()
        model.sidebarSelection = .tag("Work")
        await wait("the tag's items are listed") { Set(model.displayedItems.map(\.id)) == ["a", "b"] }
        model.sidebarSelection = .tag("Work/Clients")
        await wait("only the nested tag's item is listed") { model.displayedItems.map(\.id) == ["b"] }
    }

    func testASelectedTagThatNoItemHasAnyMoreSelectsAllItems() async {
        let (model, items) = await taggedSUT()
        model.sidebarSelection = .tag("Home")
        model.metadataItems = items.filter { $0.id != "c" }
        await wait("the selection moves to All Items") { model.sidebarSelection == .allItems }
    }

    func testHidingTheSelectedCategorySelectsAllItems() async {
        let (model, _) = await taggedSUT()
        model.sidebarSelection = .favorites
        model.hiddenSidebarCategories = [HiddenSidebarCategories.verificationCodes]
        XCTAssertEqual(model.sidebarSelection, .favorites, "hiding another category keeps the selection")
        XCTAssertFalse(model.showsInSidebar(.verificationCodes))
        model.hiddenSidebarCategories.insert(HiddenSidebarCategories.favorites)
        XCTAssertEqual(model.sidebarSelection, .allItems)

        model.sidebarSelection = .tag("Work")
        model.hiddenSidebarCategories.insert(HiddenSidebarCategories.tags)
        XCTAssertEqual(model.sidebarSelection, .allItems, "hiding Tags hides every tag")
        XCTAssertTrue(model.showsInSidebar(.trash))
    }

    func testHiddenCategoryItemsStayInAllItems() async {
        let (model, items) = await taggedSUT()
        model.hiddenSidebarCategories = Set(HiddenSidebarCategories.all)
        model.refreshItems()
        await wait("every item is listed") { model.displayedItems.count == items.count }
    }

    func testLockForgetsTags() async {
        let (model, _) = await taggedSUT()
        model.sidebarSelection = .tag("Work")
        model.clear()
        XCTAssertTrue(model.tagTree.isEmpty)
        XCTAssertEqual(model.sidebarSelection, .allItems)
    }
}

// MARK: - Vault list refresh

extension VaultBrowserViewModelGlobalSearchTests {

    func testRepeatedRefreshesOfAnUnchangedVaultPublishNothing() async {
        await wait("the vault list loads") { sut.metadataItems.count == 2 }
        let revision = sut.itemsRevision
        for _ in 0..<5 { sut.refreshCounts() }
        try? await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(sut.itemsRevision, revision, "an unchanged list must not re-run dependent work")
        XCTAssertEqual(sut.currentItem(id: "1")?.name, "GitHub")
    }

    func testAChangedVaultIsPublishedWithItsLookups() async {
        await wait("the vault list loads") { sut.metadataItems.count == 2 }
        let revision = sut.itemsRevision
        await vault.populate(items: [sampleLogin], folders: [], organizations: [], collections: [], syncedAt: .now)
        sut.refreshCounts()
        await wait("the deleted card is gone") { sut.metadataItems.count == 1 }
        XCTAssertGreaterThan(sut.itemsRevision, revision)
        XCTAssertNil(sut.currentItem(id: "2"))
    }
}

// MARK: - Selection reload and search recovery

extension VaultBrowserViewModelGlobalSearchTests {

    func testAFailedReloadKeepsTheSelection() async {
        sut.itemSelection = sampleLogin
        vault.itemDetailError = VaultError.decryptionFailed("test")
        sut.refreshItemSelection()
        await settle()
        XCTAssertEqual(sut.itemSelection?.id, "1", "only a missing item is deselected")
        let reload = await sut.reloadSelection(id: "1")
        guard case .failed = reload else { return XCTFail("expected .failed, got \(reload)") }
    }

    func testAMissingItemReloadsAsGone() async {
        let reload = await sut.reloadSelection(id: "missing")
        guard case .gone = reload else { return XCTFail("expected .gone, got \(reload)") }
    }

    func testAccessModeRefreshKeepsTheSelectionWhenReadingFails() async {
        sut.itemSelection = sampleLogin
        vault.itemDetailError = VaultError.vaultLocked
        await sut.refreshAccessMode()
        XCTAssertEqual(sut.itemSelection?.id, "1")
    }

    func testSearchScopeIsNamedAndSearchAllItemsKeepsTheQuery() async {
        sut.sidebarSelection = .type(.login)
        sut.searchQuery = "zzz"
        XCTAssertEqual(sut.searchScopeTitle, "Login")
        sut.searchAllItems()
        XCTAssertEqual(sut.sidebarSelection, .allItems)
        XCTAssertEqual(sut.searchQuery, "zzz")
        XCTAssertNil(sut.searchScopeTitle)
    }

    func testGlobalSearchHasNoScopeAndKeepsTheQueryWhenWidened() async {
        sut.sidebarSelection = .favorites
        sut.activateGlobalSearch()
        sut.searchQuery = "git"
        XCTAssertNil(sut.searchScopeTitle)
        sut.searchAllItems()
        XCTAssertFalse(sut.isGlobalSearch)
        XCTAssertEqual(sut.searchQuery, "git")
        XCTAssertEqual(sut.sidebarSelection, .allItems)
    }
}

// MARK: - Trash batches and folder drops

/// Records calls; IDs in `failing` throw.
private final class RecordingTrashUseCase: RestoreVaultItemUseCase, PermanentDeleteVaultItemUseCase {
    var failing: Set<String> = []
    /// IDs the repository refuses as no longer in Trash.
    var refusing: Set<String> = []
    /// Runs after each call, before the next one: a sync landing mid-batch.
    var afterCall: ((String) async -> Void)?
    private(set) var calls: [String] = []
    func execute(id: String) async throws {
        calls.append(id)
        if failing.contains(id) { throw VaultError.revisionConflict }
        if refusing.contains(id) { throw VaultError.notInTrash }
        await afterCall?(id)
    }
}

extension VaultBrowserViewModelGlobalSearchTests {

    private func trashed(_ id: String) -> VaultItem {
        VaultItem(id: id, name: id, isFavorite: false, isDeleted: true, creationDate: .now, revisionDate: .now,
                  content: .secureNote(SecureNoteContent(notes: nil, customFields: [])))
    }

    private func trashSUT(_ useCase: RecordingTrashUseCase) async -> VaultBrowserViewModel {
        await vault.populate(items: [sampleLogin, sampleCard, trashed("t1"), trashed("t2"), trashed("t3")],
                             folders: [], organizations: [], collections: [], syncedAt: .now)
        let syncRepo = MockSyncTimestampRepository(storedDate: nil)
        let model = VaultBrowserViewModel(
            vault: vault, search: RepositorySearchVaultUseCase(vault: vault),
            delete: StubDeleteUseCase(), permanentDelete: useCase, restore: useCase,
            createFolder: StubCreateFolder(), renameFolder: StubRenameFolder(), deleteFolder: StubDeleteFolder(),
            moveItem: StubMoveItem(), createCollection: StubCreateCollection(), renameCollection: StubRenameCollection(),
            deleteCollection: StubDeleteCollection(), syncTimestamp: syncRepo,
            getLastSyncDate: GetLastSyncDateUseCaseImpl(repository: syncRepo))
        await model.refreshAccessMode()
        return model
    }

    func testBatchRestoreKeepsGoingAndReportsPartialFailure() async {
        let useCase = RecordingTrashUseCase()
        useCase.failing = ["t2"]
        let model = await trashSUT(useCase)
        await model.restore(ids: ["t1", "t2", "t3"])
        XCTAssertEqual(useCase.calls, ["t1", "t2", "t3"], "one failure does not stop the rest")
        XCTAssertEqual(model.actionError?.hasPrefix("1 of 3 items could not be restored"), true, model.actionError ?? "")
    }

    func testBulkTrashOffersUndoAndEmptyTrashUsesOnePermanentRequest() async {
        let useCase = RecordingTrashUseCase()
        let model = await trashSUT(useCase)
        var batches: [[String]] = []
        vault.bulkDeletion = { ids, permanent in
            XCTAssertEqual(permanent, !batches.isEmpty)
            batches.append(ids.sorted())
            return true
        }
        await model.moveToTrash(ids: ["2", "1"])
        XCTAssertEqual(model.removalUndo.pending?.itemIDs, ["2", "1"])
        await model.emptyTrash()
        XCTAssertEqual(batches, [["1", "2"], ["t1", "t2", "t3"]])
        XCTAssertTrue(useCase.calls.isEmpty)
    }

    func testAmbiguousDeletionSyncsWithoutReplaying() async {
        let useCase = RecordingTrashUseCase()
        let model = await trashSUT(useCase)
        vault.bulkDeletion = { _, _ in throw URLError(.timedOut) }
        var syncs = 0
        model.syncAction = {
            syncs += 1
            return SyncResult(syncedAt: .now, totalCiphers: 5, failedDecryptionCount: 0)
        }
        await model.emptyTrash()
        XCTAssertEqual(syncs, 1)
        XCTAssertTrue(useCase.calls.isEmpty)
        XCTAssertNotNil(model.actionError)
    }

    func testBatchDeleteWithoutFailuresReportsNothing() async {
        let useCase = RecordingTrashUseCase()
        let model = await trashSUT(useCase)
        await model.permanentlyDelete(ids: ["t1", "t3"])
        XCTAssertEqual(useCase.calls, ["t1", "t3"])
        XCTAssertNil(model.actionError)
    }

    func testABatchDeleteSkipsAnItemRestoredMeanwhile() async {
        let useCase = RecordingTrashUseCase()
        let model = await trashSUT(useCase)
        let vault = self.vault!
        let restoredT2 = VaultItem(id: "t2", name: "t2", isFavorite: false, isDeleted: false, creationDate: .now,
                                   revisionDate: .now, content: .secureNote(SecureNoteContent(notes: nil, customFields: [])))
        useCase.afterCall = { id in
            guard id == "t1" else { return }
            await vault.populate(items: [self.trashed("t3"), restoredT2], folders: [], organizations: [],
                                 collections: [], syncedAt: .now)
        }
        await model.permanentlyDelete(ids: ["t1", "t2", "t3"])
        XCTAssertEqual(useCase.calls, ["t1", "t3"], "the restored item is never sent for permanent deletion")
        XCTAssertEqual(model.actionError, "1 item was restored and kept.")
    }

    func testARefusalFromTheRepositoryCountsAsKept() async {
        let useCase = RecordingTrashUseCase()
        // The list still says "trashed", but the repository's own check under the lease wins.
        useCase.refusing = ["t1"]
        let model = await trashSUT(useCase)
        await model.permanentlyDelete(ids: ["t1", "t2"])
        XCTAssertEqual(model.actionError, "1 item was restored and kept.")
    }

    func testEmptyTrashDeletesEveryTrashedItemNotOnlyTheShownOnes() async {
        let useCase = RecordingTrashUseCase()
        let model = await trashSUT(useCase)
        await model.emptyTrash()
        XCTAssertEqual(Set(useCase.calls), ["t1", "t2", "t3"])
    }

    func testBatchActionsAreRefusedWhileReadOnly() async {
        let useCase = RecordingTrashUseCase()
        let model = await trashSUT(useCase)
        model.markOfflineReadOnly()
        await model.permanentlyDelete(ids: ["t1"])
        XCTAssertTrue(useCase.calls.isEmpty)
    }

    func testTrashConfirmationStatesTheCount() {
        XCTAssertEqual(TrashDeletion.items(["a", "b", "c"]).message, "Permanently delete 3 items? This can't be undone.")
        XCTAssertEqual(TrashDeletion.items(["a"]).message, "Permanently delete 1 item? This can't be undone.")
        XCTAssertEqual(TrashDeletion.everything(count: 5).title, "Empty Trash?")
        XCTAssertTrue(TrashDeletion.everything(count: 5).isEverything)
        XCTAssertEqual(TrashView.title("Restore", count: 3), "Restore 3 Items")
        XCTAssertEqual(TrashView.title("Restore", count: 1), "Restore")
        XCTAssertEqual(VaultBrowserViewModel.trashBatchFailureMessage(failed: 1, total: 1, verb: "deleted", reason: "Conflict."),
                       "The item could not be deleted: Conflict.")
    }

    func testFolderDropsAcceptOnlyKnownWritableActiveItems() async {
        await wait("the vault list loads") { sut.metadataItems.count == 2 }
        let (accepted, rejected) = sut.folderDropIDs(["1\n2", "2", "not-an-item", "rm -rf /"])
        XCTAssertEqual(accepted, ["1", "2"], "newline-joined multi-row drags are split, duplicates ignored")
        XCTAssertEqual(rejected, 2)
    }

    func testAFolderDropOfOnlyUnknownTextIsRefused() async {
        await sut.refreshAccessMode()
        await wait("the vault list loads") { sut.metadataItems.count == 2 }
        XCTAssertFalse(sut.dropItems(["https://example.com"], onFolder: "f"))
        XCTAssertNil(sut.actionError)
        XCTAssertTrue(sut.dropItems(["1", "nope"], onFolder: "f"))
        XCTAssertEqual(sut.actionError, "1 item was not moved: it is in Trash, read-only or no longer in the vault.")
    }
}

// MARK: - Search field focus on launch and activation (macOS)

final class SearchFieldAutoFocusPolicyTests: XCTestCase {
    func testLaunchAndActivationFocusTheSearchField() {
        XCTAssertTrue(SearchFieldAutoFocusPolicy.shouldFocus(.appeared, modalOpen: false))
        XCTAssertTrue(SearchFieldAutoFocusPolicy.shouldFocus(.appActivated, modalOpen: false))
        XCTAssertTrue(SearchFieldAutoFocusPolicy.shouldFocus(.windowBecameKey(fromChild: false), modalOpen: false),
                      "coming back from another window (Settings) counts as the window getting focus")
    }

    func testClosingASheetOrPopoverKeepsTheFocusItChose() {
        XCTAssertFalse(SearchFieldAutoFocusPolicy.shouldFocus(.windowBecameKey(fromChild: true), modalOpen: false))
    }

    func testAnOpenSheetOrEditorIsNeverInterrupted() {
        XCTAssertFalse(SearchFieldAutoFocusPolicy.shouldFocus(.appeared, modalOpen: true))
        XCTAssertFalse(SearchFieldAutoFocusPolicy.shouldFocus(.appActivated, modalOpen: true))
        XCTAssertFalse(SearchFieldAutoFocusPolicy.shouldFocus(.windowBecameKey(fromChild: false), modalOpen: true))
    }
}
