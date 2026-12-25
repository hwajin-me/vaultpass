import XCTest
@testable import VaultPass

@MainActor
final class VaultBrowserViewModelSyncStatusTests: XCTestCase {

    private var vault:    MockVaultRepository!
    private var syncRepo: MockSyncTimestampRepository!
    private var sut:      VaultBrowserViewModel!

    override func setUp() async throws {
        try await super.setUp()
        vault    = MockVaultRepository()
        syncRepo = MockSyncTimestampRepository(storedDate: nil)
        sut = makeViewModel()
        // The model starts read-only until its first (off-main) load checks the vault; tests
        // that write would otherwise race that load.
        for _ in 0..<300 where sut.isReadOnly { try await Task.sleep(for: .milliseconds(10)) }
    }

    /// The offline copy is only rewritten by a sync: an edit asks for one once it settles.
    func testAnEditAsksForOneEarlySyncAfterItSettles() {
        XCTAssertTrue(sut.allowMutation())
        let edited = try! XCTUnwrap(sut.lastLocalEditAt)
        XCTAssertFalse(sut.consumeSnapshotRefresh(now: edited.addingTimeInterval(1)))
        let settled = edited.addingTimeInterval(VaultBrowserViewModel.snapshotRefreshDelay)
        XCTAssertTrue(sut.consumeSnapshotRefresh(now: settled))
        XCTAssertFalse(sut.consumeSnapshotRefresh(now: settled), "asked once per edit burst")
        XCTAssertTrue(sut.allowMutation())
        sut.clear()
        XCTAssertFalse(sut.consumeSnapshotRefresh(now: .distantFuture), "a lock drops the request")
    }

    func testPartialAndUnsupportedIssuesSurviveResultAndClearOnLock() {
        let partial = CipherDecryptionFailure(cipherID: "personal", cipherType: 1,
            isOrganization: false, reason: "partialDecryption", failedFieldNames: ["password"])
        let unsupported = CipherDecryptionFailure(cipherID: "future", cipherType: 99,
            isOrganization: false, reason: "unsupportedCipherType(99)", failedFieldNames: [])
        for issue in [partial, unsupported] {
            sut.recordSyncResult(SyncResult(decryptionFailures: [issue], syncedAt: Date(), totalCiphers: 1, failedDecryptionCount: 0))
            XCTAssertFalse(sut.syncAlerts.isEmpty)
            XCTAssertEqual(sut.decryptionFailures, [issue])
            XCTAssertEqual(sut.unsupportedCipherCount, issue == unsupported ? 1 : 0)
            sut.clear()
            XCTAssertTrue(sut.syncAlerts.isEmpty)
            XCTAssertTrue(sut.decryptionFailures.isEmpty)
            XCTAssertEqual(sut.unsupportedCipherCount, 0)
        }
    }

    /// A copy has no link to the undecrypted original, so its empty fields would be saved as real.
    func testPartlyDecryptedItemCannotBeDuplicatedAndExportWarns() {
        final class Unreadable: CipherPreservedState { var hasUnreadableFields: Bool { true } }
        var login = LoginContent(username: nil, password: "", uris: [], totp: nil, notes: nil, customFields: [])
        login.updateContext = CipherUpdateContext(state: Unreadable())
        let item = VaultItem(id: "a", name: "A", isFavorite: false, isDeleted: false, creationDate: Date(),
                             revisionDate: Date(), content: .login(login))
        sut.duplicate(item)
        XCTAssertNil(sut.pendingDuplicate)
        XCTAssertNil(sut.createItemType)
        XCTAssertNotNil(sut.actionError)
        XCTAssertTrue(CredentialExchangeViewModel.exportSummary(items: [item]).contains("could not be decrypted"))
    }

    private func makeViewModel(storedDate: Date? = nil, search: (any SearchVaultUseCase)? = nil) -> VaultBrowserViewModel {
        let repo    = MockSyncTimestampRepository(storedDate: storedDate)
        syncRepo    = repo
        let useCase = GetLastSyncDateUseCaseImpl(repository: repo)
        return VaultBrowserViewModel(
            vault:           vault,
            search:          search ?? RepositorySearchVaultUseCase(vault: vault),
            delete:          StubVaultDeleteUseCase(),
            permanentDelete: StubVaultPermanentDeleteUseCase(),
            restore:         StubVaultRestoreUseCase(),
            createFolder:     StubCreateFolder(),
            renameFolder:     StubRenameFolder(),
            deleteFolder:     StubDeleteFolder(),
            moveItem:         StubMoveItem(),
            createCollection: StubCreateCollection(),
            renameCollection: StubRenameCollection(),
            deleteCollection: StubDeleteCollection(),
            syncTimestamp:    repo,
            getLastSyncDate:  useCase
        )
    }

    func testOfflineTransitionPreservesCreateDraft() async throws {
        sut.createItemType = .login
        XCTAssertEqual(sut.createItemType, .login, "precondition: the create sheet opened")
        vault.offlineReadOnly = true
        await sut.refreshAccessMode()
        XCTAssertEqual(sut.createItemType, .login)
        XCTAssertTrue(sut.isReadOnly)
    }

    /// Red-team P2: a lock during a multi-item undo stops the remaining restores and must not
    /// refill the selection of the next session.
    func testLockDuringUndoStopsRestoresAndLeavesSelectionUntouched() async throws {
        @MainActor final class Restores { var ids: [String] = [] }
        let restores = Restores()
        sut.offerArchiveUndo(["a", "b", "c"]) { id in
            restores.ids.append(id)
            if id == "a" {
                NotificationCenter.default.post(name: .vaultDidLock, object: nil)
                try await Task.sleep(for: .milliseconds(20))
            }
        }
        await sut.undoLastRemoval()
        try await Task.sleep(for: .milliseconds(50))  // any reselection task would have run
        XCTAssertEqual(restores.ids, ["a"], "b and c are not restored after the lock")
        XCTAssertTrue(sut.selectedItemIDs.isEmpty, "no selection from the ended session")
        XCTAssertNil(sut.itemSelection)
        XCTAssertNil(sut.removalUndo.pending)
    }

    func testOnlyExplicitSyncUsesManualAction() async {
        var calls = [String]()
        let result = SyncResult(syncedAt: .now, totalCiphers: 0, failedDecryptionCount: 0)
        sut.syncAction = { calls.append("automatic"); return result }
        sut.manualSyncAction = { calls.append("manual"); return result }
        await sut.syncNow()
        await sut.syncNow(manual: true)
        sut.manualSyncAction = nil
        await sut.syncNow(manual: true)
        XCTAssertEqual(calls, ["automatic", "manual", "automatic"])
    }

    func testManualSyncCannotOverlapOrPublishAfterLock() async {
        var pending: CheckedContinuation<SyncResult, Never>?
        sut.syncAction = { throw SyncError.networkUnavailable }
        sut.manualSyncAction = { await withCheckedContinuation { pending = $0 } }
        let run = Task { await self.sut.syncNow(manual: true) }
        for _ in 0..<300 where pending == nil { await Task.yield() }
        guard let pending else { run.cancel(); return XCTFail("Manual action did not start") }
        XCTAssertFalse(sut.canSync)
        let second = await sut.syncNow(manual: true)
        XCTAssertFalse(second)
        sut.cancelSync()
        pending.resume(returning: SyncResult(syncedAt: .now, totalCiphers: 0, failedDecryptionCount: 0))
        let completed = await run.value
        XCTAssertFalse(completed)
        XCTAssertNil(sut.lastSyncedAt)
        XCTAssertFalse(sut.isSyncing)
    }

    func testLockIgnoresLateSuccessfulSync() async {
        var continuation: CheckedContinuation<SyncResult, Never>?
        sut.syncAction = { await withCheckedContinuation { continuation = $0 } }
        let running = Task { await self.sut.syncNow() }
        while continuation == nil { await Task.yield() }
        sut.cancelSync()
        continuation?.resume(returning: SyncResult(syncedAt: .now, totalCiphers: 0, failedDecryptionCount: 0))
        await running.value
        XCTAssertNil(sut.lastSyncedAt)
        XCTAssertNil(sut.syncErrorMessage)
        XCTAssertFalse(sut.isSyncing)
    }

    /// Audit M5 / connection loss: a populated vault goes offline read-only without an
    /// error banner, and the next sync brings it back online.
    func testConnectionFailureShowsOfflineStateAndRetryRecovers() async {
        sut.syncAction = { throw SyncError.networkUnavailable }
        let failed = await sut.syncNow()
        XCTAssertFalse(failed)
        XCTAssertNil(sut.syncErrorMessage, "Offline is a state, not an error")
        XCTAssertEqual(sut.accessMode, .offlineReadOnly)
        XCTAssertTrue(sut.isReadOnly)

        sut.syncAction = { SyncResult(syncedAt: .now, totalCiphers: 0, failedDecryptionCount: 0) }
        let recovered = await sut.syncNow()
        XCTAssertTrue(recovered)
        XCTAssertEqual(sut.accessMode, .online)
        XCTAssertFalse(sut.isReadOnly)
    }

    func testServerFailureShowsErrorAndReadOnly() async {
        sut.syncAction = { throw SyncError.decryptionFailed }
        let succeeded = await sut.syncNow()
        XCTAssertFalse(succeeded)
        XCTAssertNotNil(sut.syncErrorMessage)
        XCTAssertEqual(sut.accessMode, .offlineReadOnly)
    }

    /// Master password re-prompt: only a wrong password says "incorrect".
    func testVerificationMessagesDistinguishCauses() {
        XCTAssertEqual(VaultBrowserViewModel.verificationMessage(for: AuthError.invalidCredentials), "Incorrect master password.")
        XCTAssertEqual(VaultBrowserViewModel.verificationMessage(for: AuthError.verificationRateLimited),
                       AuthError.verificationRateLimited.errorDescription)
        XCTAssertEqual(VaultBrowserViewModel.verificationMessage(for: AuthError.verificationUnavailable),
                       AuthError.verificationUnavailable.errorDescription)
        XCTAssertNotEqual(AuthError.verificationRateLimited.errorDescription, AuthError.verificationUnavailable.errorDescription)
    }

    func testCancellingManualSyncPropagatesAndAllowsRetry() async throws {
        var started = false
        var cancelled = false
        sut.syncAction = { throw SyncError.networkUnavailable }
        sut.manualSyncAction = {
            started = true
            do { try await Task.sleep(for: .seconds(3)) }
            catch { cancelled = Task.isCancelled; throw error }
            throw SyncError.networkUnavailable
        }
        let running = Task { await self.sut.syncNow(manual: true) }
        for _ in 0..<100 where !started { try await Task.sleep(for: .milliseconds(5)) }
        running.cancel()
        let success = await running.value
        XCTAssertFalse(success)
        XCTAssertTrue(cancelled)
        XCTAssertTrue(sut.canSync)
        XCTAssertNil(sut.syncErrorMessage)
    }

    func testCancellationDoesNotPresentSyncError() async {
        sut.syncAction = { throw CancellationError() }
        await sut.syncNow()
        XCTAssertNil(sut.syncErrorMessage)
    }

    func testSyncCommandAllowsOfflineRecovery() async {
        await sut.refreshAccessMode()
        XCTAssertFalse(sut.canSync)
        sut.syncAction = { SyncResult(syncedAt: .now, totalCiphers: 0, failedDecryptionCount: 0) }
        XCTAssertTrue(sut.canSync)
        vault.offlineReadOnly = true
        await sut.refreshAccessMode()
        XCTAssertTrue(sut.canSync)
    }

    func testReconnectRecordsServerTimestampAndIssueState() async {
        vault.offlineReadOnly = true
        await sut.refreshAccessMode()
        let date = Date(timeIntervalSince1970: 1234)
        let issue = PendingPasskeyIssue(id: UUID(), reason: "retry")
        sut.syncAction = {
            self.vault.offlineReadOnly = false
            return SyncResult(pendingPasskeyIssues: [issue], pendingPasskeyRetry: true,
                              syncedAt: date, totalCiphers: 3, failedDecryptionCount: 1)
        }
        await sut.syncNow()
        XCTAssertFalse(sut.isReadOnly)
        XCTAssertEqual(sut.lastSyncedAt, date)
        XCTAssertEqual(sut.pendingPasskeyIssues, [issue])
        XCTAssertFalse(sut.syncAlerts.isEmpty)
        sut.discardSyncIssueAction = { _ in }
        await sut.discardSyncIssue(issue.id)
        XCTAssertTrue(sut.pendingPasskeyIssues.isEmpty)
        sut.recordSyncResult(SyncResult(syncedAt: date, totalCiphers: 3, failedDecryptionCount: 0))
        XCTAssertTrue(sut.syncAlerts.isEmpty)
    }

    func testSearchDebounceKeepsLatestQuery() async throws {
        let search = BrowserSearchSpy()
        sut = makeViewModel(search: search)
        sut.searchQuery = "first"
        sut.searchQuery = "latest"
        try await Task.sleep(for: .milliseconds(350))
        XCTAssertEqual(search.queries.filter { !$0.isEmpty }, ["latest"])
    }

    func testCancelledSearchCannotOverwriteNewerResult() async throws {
        let search = BrowserSearchSpy()
        sut = makeViewModel(search: search)
        sut.searchQuery = "slow"
        try await Task.sleep(for: .milliseconds(250))
        sut.searchQuery = "latest"
        try await Task.sleep(for: .milliseconds(550))
        XCTAssertEqual(sut.displayedItems.map(\.id), ["latest"])
    }

    func testManualSyncUsesActionAndClearsProgressAfterFailure() async {
        await sut.refreshAccessMode()
        var calls = 0
        sut.syncAction = {
            calls += 1
            XCTAssertTrue(self.sut.isSyncing)
            XCTAssertFalse(self.sut.canSync)
            throw NSError(domain: "Sync", code: 1)
        }
        await sut.syncNow()
        XCTAssertEqual(calls, 1)
        XCTAssertFalse(sut.isSyncing)
        XCTAssertNotNil(sut.syncErrorMessage)
    }

    func testAcceptedShareRefreshErrorClearsSelectionAndRequestsSync() async throws {
        let item = VaultItem(id: "cipher", name: "Item", isFavorite: false,
            isDeleted: false, creationDate: .now, revisionDate: .now,
            content: .secureNote(SecureNoteContent(notes: "", customFields: [])))
        sut.itemSelection = item
        vault.sharedItemError = SharingError.sharedButRefreshNeeded(item.id)
        do {
            try await sut.shareItem(item, organizationId: "org", collectionIds: ["c"])
            XCTFail("Refresh failure was hidden")
        } catch { XCTAssertEqual(error as? SharingError, .sharedButRefreshNeeded(item.id)) }
        XCTAssertNil(sut.itemSelection)
        XCTAssertNil(sut.lastSyncedAt)
        XCTAssertEqual(sut.syncErrorMessage, SharingError.sharedButRefreshNeeded(item.id).localizedDescription)
    }

    func testOfflineRefreshBlocksCreateEditAndDelete() async {
        vault.offlineReadOnly = true
        sut.refreshItems()
        await sut.refreshAccessMode()
        sut.triggerEdit()
        XCTAssertEqual(sut.editTrigger, 0)
        sut.createItemType = .login
        XCTAssertNil(sut.createItemType)
        await sut.performSoftDelete(id: "cipher")
        XCTAssertEqual(sut.actionError, VaultAccessError.readOnly.localizedDescription)
        sut.actionError = nil
        await sut.performRestore(id: "cipher")
        XCTAssertEqual(sut.actionError, VaultAccessError.readOnly.localizedDescription)
        sut.actionError = nil
        await sut.performPermanentDelete(id: "cipher")
        XCTAssertEqual(sut.actionError, VaultAccessError.readOnly.localizedDescription)
        sut.actionError = nil
        sut.toggleFavorite(item: VaultItem(id: "cipher", name: "Item", isFavorite: false,
            isDeleted: false, creationDate: Date(), revisionDate: Date(),
            content: .secureNote(SecureNoteContent(notes: nil, customFields: []))))
        XCTAssertEqual(sut.actionError, VaultAccessError.readOnly.localizedDescription)
        vault.offlineReadOnly = false
        await sut.refreshAccessMode()
        sut.triggerEdit()
        XCTAssertEqual(sut.editTrigger, 1)
        sut.createItemType = .login
        XCTAssertEqual(sut.createItemType, .login)
    }

    // MARK: - 1. lastSyncedAt is nil when repository has no stored date

    func testInit_lastSyncedAt_isNil_whenNoStoredDate() async {
        XCTAssertNil(sut.lastSyncedAt)
    }

    // MARK: - 2. lastSyncedAt is loaded from use case on init

    func testInit_lastSyncedAt_loadedFromUseCase() async {
        let stored = Date(timeIntervalSince1970: 1_000_000)
        let vm = makeViewModel(storedDate: stored)
        XCTAssertEqual(vm.lastSyncedAt, stored)
    }

    // MARK: - 3. syncStatusLabel is "Never synced" when no date

    func testInit_syncStatusLabel_isNeverSynced_whenNoDate() async {
        XCTAssertEqual(sut.syncStatusLabel, "Never synced")
    }

    // MARK: - 4. handleSyncCompleted updates lastSyncedAt and calls recordSuccessfulSync

    func testHandleSyncCompleted_updatesLastSyncedAt_andRecordsTimestamp() async {
        let date = Date()
        sut.handleSyncCompleted(syncedAt: date)

        XCTAssertEqual(sut.lastSyncedAt, date)
        XCTAssertTrue(syncRepo.recordCalled, "recordSuccessfulSync() should be called on sync success")
    }

    // MARK: - 5. syncStatusLabel updates after handleSyncCompleted

    func testHandleSyncCompleted_updatesSyncStatusLabel() async {
        let date = Date()
        sut.handleSyncCompleted(syncedAt: date)

        XCTAssertNotEqual(sut.syncStatusLabel, "Never synced")
        XCTAssertTrue(sut.syncStatusLabel.hasPrefix("Synced"))
    }

    // MARK: - 6. handleSyncError does NOT call recordSuccessfulSync

    func testHandleSyncError_doesNotRecordTimestamp() async {
        sut.handleSyncError("Network unavailable")

        XCTAssertFalse(syncRepo.recordCalled, "recordSuccessfulSync() must not be called on sync failure")
    }
}

// MARK: - Stubs

private final class StubVaultDeleteUseCase: DeleteVaultItemUseCase {
    func execute(id: String) async throws {}
}
private final class StubVaultPermanentDeleteUseCase: PermanentDeleteVaultItemUseCase {
    func execute(id: String) async throws {}
}
private final class StubVaultRestoreUseCase: RestoreVaultItemUseCase {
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

@MainActor
private final class BrowserSearchSpy: SearchVaultUseCase {
    var queries: [String] = []
    func execute(query: String, in selection: SidebarSelection) async throws -> [VaultItem] {
        queries.append(query)
        if query == "slow" {
            // Deliberately ignores cancellation, as a repository may do.
            await withCheckedContinuation { continuation in
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { continuation.resume() }
            }
        }
        return [VaultItem(id: query, name: query, isFavorite: false, isDeleted: false,
            creationDate: .now, revisionDate: .now,
            content: .secureNote(SecureNoteContent(notes: nil, customFields: [])))]
    }
}
