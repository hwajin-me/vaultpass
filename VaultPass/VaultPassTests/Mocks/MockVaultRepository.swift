import Foundation
@testable import VaultPass

/// Test double for `VaultRepository`.
///
/// Tracks items stored by `SyncRepositoryImpl` via `populate(items:syncedAt:)` and
/// edit operations via `update(_:)`.
@MainActor
final class MockVaultRepository: VaultRepository {

    private var generationStorage: UInt64 = 0
    /// Simulate locking between a session snapshot and its next validation.
    var lockAfterNextSnapshot = false
    var sessionGeneration: UInt64 {
        let snapshot = generationStorage
        if lockAfterNextSnapshot {
            lockAfterNextSnapshot = false
            clearSession()
        }
        return snapshot
    }
    func populate(items: [VaultItem], folders: [Folder], organizations: [Organization],
                  collections: [OrgCollection], syncedAt: Date, expectedGeneration: UInt64) throws {
        guard expectedGeneration == generationStorage else { throw SyncError.sessionChanged }
        populate(items: items, folders: folders, organizations: organizations,
                 collections: collections, syncedAt: syncedAt)
    }
    var offlineReadOnly = false
    func isReadOnly() async -> Bool { offlineReadOnly }

    var sharedItemError: Error?
    var sharedItemResult: VaultItem?
    func shareItem(id: String, organizationId: String, collectionIds: [String]) async throws -> VaultItem {
        if let sharedItemError { throw sharedItemError }
        guard let result = sharedItemResult else { throw VaultError.itemNotFound(id) }
        return result
    }

    // MARK: - State

    private(set) var populatedItems: [VaultItem] = [] {
        didSet { revisionCounter &+= 1 }
    }
    private(set) var revisionCounter: UInt64 = 0
    // An explicit async getter: a stored property witnessing the `get async` requirement
    // made the other requirements dispatch to the wrong methods (calls lost, bus errors).
    var itemsRevision: UInt64 { get async { revisionCounter } }
    private(set) var populatedFolders: [Folder] = []
    private(set) var populatedOrganizations: [Organization] = []
    private(set) var populatedCollections: [OrgCollection] = []
    private(set) var clearVaultCalled: Bool = false

    // MARK: - update(_:) stubbing

    /// Keeps updates in `populatedItems` with a newer revision, as the real repository does.
    var storesUpdates = false
    var stubbedUpdateResult: VaultItem?
    var stubbedUpdateError: Error?
    private(set) var updateCallCount: Int = 0
    private(set) var lastUpdatedDraft: DraftVaultItem?

    // MARK: - VaultRepository (write side)

    func populate(items: [VaultItem], folders: [Folder], organizations: [Organization],
                  collections: [OrgCollection], syncedAt: Date) {
        populatedItems         = items
        populatedFolders       = folders
        populatedOrganizations = organizations
        populatedCollections   = collections
    }

    func clearVault() async { clearSession() }

    func clearSession() {
        generationStorage &+= 1
        populatedItems         = []
        populatedFolders       = []
        populatedOrganizations = []
        populatedCollections   = []
        clearVaultCalled       = true
    }

    // MARK: - VaultRepository (read side)

    var allItemsCallCount = 0
    var itemDetailCallCount = 0
    func allItems() async throws -> [VaultItem] {
        allItemsCallCount += 1
        return populatedItems
    }

    func itemsSnapshot() async throws -> VaultItemsSnapshot {
        VaultItemsSnapshot(items: populatedItems, revision: revisionCounter)
    }

    var duringFolders: (() -> Void)?
    func folders() async throws -> [Folder] {
        duringFolders?()
        return populatedFolders
    }

    func organizations() async throws -> [Organization] { populatedOrganizations }

    /// Runs inside `collections()` (e.g. to switch accounts during a permission check).
    nonisolated(unsafe) var duringCollections: (@Sendable () async -> Void)?

    func collections() async throws -> [OrgCollection] {
        await duringCollections?()
        return populatedCollections
    }

    func items(for collection: String) async throws -> [VaultItem] {
        populatedItems.filter { $0.collectionIds.contains(collection) }
    }

    func items(for selection: SidebarSelection) async throws -> [VaultItem] {
        switch selection {
        case .allItems:
            return populatedItems
        case .favorites:
            return populatedItems.filter(\.isFavorite)
        case .template(let template):
            return populatedItems.filter { !$0.isDeleted && $0.template == template }
        case .type(let itemType):
            return populatedItems.filter { $0.content.matchesType(itemType) }
        case .folder(let folderId):
            return populatedItems.filter { $0.folderId == folderId }
        case .trash:
            return populatedItems.filter(\.isDeleted)
        case .archive:
            return populatedItems.filter { $0.isArchived && !$0.isDeleted }
        case .passkeys:
            return populatedItems.filter { item in
                guard !item.isDeleted, !item.isArchived, case .login(let login) = item.content else { return false }
                return !login.passkeys.isEmpty
            }
        case .verificationCodes:
            return populatedItems.filter { item in
                guard !item.isDeleted, case .login(let l) = item.content, let t = l.totp else { return false }
                return !t.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }
        case .newFolder:
            return []
        case .organization(let orgId):
            let orgColIds = Set(populatedCollections.filter { $0.organizationId == orgId }.map(\.id))
            return populatedItems.filter { $0.collectionIds.contains(where: { orgColIds.contains($0) }) }
        case .collection(let colId):
            return populatedItems.filter { $0.collectionIds.contains(colId) }
        case .newCollection, .securityCheck:
            return []
        case .tag(let path):
            return populatedItems.filter { !$0.isDeleted && ItemTags.item($0, hasTag: path) }
        }
    }

    var searchError: Error?
    func searchItems(query: String, in selection: SidebarSelection) async throws -> [VaultItem] {
        if let searchError { throw searchError }
        let base = try await items(for: selection)
        guard !query.isEmpty else { return base }
        return base.filter { $0.name.localizedCaseInsensitiveContains(query) }
    }

    func itemCounts() async throws -> [SidebarSelection: Int] { [:] }

    /// Thrown by `itemDetail` instead of a lookup, when set.
    var itemDetailError: Error?

    /// Runs inside `itemDetail(id:)` with the 1-based call number (e.g. to switch accounts).
    nonisolated(unsafe) var duringItemDetail: (@Sendable (Int) async -> Void)?

    func itemDetail(id: String) async throws -> VaultItem {
        itemDetailCallCount += 1
        await duringItemDetail?(itemDetailCallCount)
        if let itemDetailError { throw itemDetailError }
        guard let item = populatedItems.first(where: { $0.id == id }) else {
            throw VaultError.itemNotFound(id)
        }
        return item
    }

    func update(_ draft: DraftVaultItem) async throws -> VaultItem {
        updateCallCount += 1
        lastUpdatedDraft = draft
        if let error = stubbedUpdateError { throw error }
        if storesUpdates, let index = populatedItems.firstIndex(where: { $0.id == draft.id }) {
            let item = VaultItem(draft)
            let stored = VaultItem(id: item.id, name: item.name, isFavorite: item.isFavorite, isDeleted: item.isDeleted,
                creationDate: item.creationDate, revisionDate: item.revisionDate.addingTimeInterval(1), content: item.content,
                reprompt: item.reprompt, attachments: item.attachments, folderId: item.folderId,
                organizationId: item.organizationId, collectionIds: item.collectionIds, access: item.access)
            populatedItems[index] = stored
            return stored
        }
        guard let result = stubbedUpdateResult else {
            throw VaultError.itemNotFound(draft.id)
        }
        return result
    }

    // MARK: - create(_:) stubbing

    /// Keeps created items, and deletes for good only from the Trash, as the real repository does.
    var storesCreations = false
    var stubbedCreateResult: VaultItem?
    var stubbedCreateError: Error?
    private(set) var createCallCount: Int = 0
    private(set) var lastCreatedDraft: DraftVaultItem?

    func create(_ draft: DraftVaultItem) async throws -> VaultItem {
        createCallCount += 1
        lastCreatedDraft = draft
        if let error = stubbedCreateError { throw error }
        guard let result = stubbedCreateResult else {
            let item = VaultItem(draft)
            if storesCreations { populatedItems.append(item) }
            return item
        }
        return result
    }

    // MARK: - deleteItem stubbing

    var bulkDeletion: (([String], Bool) throws -> Bool)?
    func tryBulkDelete(ids: [String], permanent: Bool) async throws -> Bool {
        try bulkDeletion?(ids, permanent) ?? false
    }

    var stubbedDeleteError: Error?
    private(set) var deleteCallCount: Int = 0
    private(set) var lastDeletedId: String?

    func deleteItem(id: String) async throws {
        deleteCallCount += 1
        lastDeletedId = id
        if let error = stubbedDeleteError { throw error }
        if storesCreations, let index = populatedItems.firstIndex(where: { $0.id == id }) {
            populatedItems[index] = populatedItems[index].with(isDeleted: true)
            return
        }
        populatedItems.removeAll { $0.id == id }
    }

    // MARK: - permanentDeleteItem stubbing

    var stubbedPermanentDeleteError: Error?
    private(set) var permanentDeleteCallCount: Int = 0
    private(set) var lastPermanentDeletedId: String?

    func permanentDeleteItem(id: String) async throws {
        permanentDeleteCallCount += 1
        lastPermanentDeletedId = id
        if let error = stubbedPermanentDeleteError { throw error }
        if storesCreations, populatedItems.contains(where: { $0.id == id && !$0.isDeleted }) { throw VaultError.notInTrash }
        populatedItems.removeAll { $0.id == id }
    }

    // MARK: - restoreItem stubbing

    var stubbedRestoreError: Error?
    private(set) var restoreCallCount: Int = 0
    private(set) var lastRestoredId: String?

    func restoreItem(id: String) async throws {
        restoreCallCount += 1
        lastRestoredId = id
        if let error = stubbedRestoreError { throw error }
    }

    // MARK: - Archive stubbing

    var stubbedArchiveError: Error?
    var archiveSupported = true
    private(set) var archiveCalls: [(archived: Bool, id: String)] = []

    func setArchived(_ archived: Bool, id: String) async throws {
        archiveCalls.append((archived, id))
        if let error = stubbedArchiveError { throw error }
        if let index = populatedItems.firstIndex(where: { $0.id == id }) {
            populatedItems[index] = populatedItems[index].with(archivedDate: .some(archived ? Date() : nil))
        }
    }

    func isArchiveSupported() async -> Bool { archiveSupported }

    // MARK: - updateAttachments stubbing

    private(set) var updateAttachmentsCallCount: Int = 0
    private(set) var lastUpdatedAttachments: [Attachment]?
    private(set) var lastUpdateAttachmentsCipherId: String?

    func updateAttachments(_ attachments: [Attachment], for cipherId: String) async {
        updateAttachmentsCallCount += 1
        lastUpdatedAttachments = attachments
        lastUpdateAttachmentsCipherId = cipherId
        // Patch in-memory state so allItems() reflects the update
        if let idx = populatedItems.firstIndex(where: { $0.id == cipherId }) {
            let old = populatedItems[idx]
            populatedItems[idx] = VaultItem(
                id:             old.id,
                name:           old.name,
                isFavorite:     old.isFavorite,
                isDeleted:      old.isDeleted,
                creationDate:   old.creationDate,
                revisionDate:   old.revisionDate,
                content:        old.content,
                reprompt:       old.reprompt,
                attachments:    attachments,
                folderId:       old.folderId,
                organizationId: old.organizationId,
                collectionIds:  old.collectionIds
            )
        }
    }

    // MARK: - Folder CRUD stubbing

    var stubbedCreateFolderResult: Folder?
    var stubbedCreateFolderError: Error?

    func createFolder(name: String) async throws -> Folder {
        if let error = stubbedCreateFolderError { throw error }
        let folder = stubbedCreateFolderResult ?? Folder(id: UUID().uuidString, name: name)
        populatedFolders.append(folder)
        return folder
    }

    func renameFolder(id: String, name: String) async throws -> Folder {
        let folder = Folder(id: id, name: name)
        if let idx = populatedFolders.firstIndex(where: { $0.id == id }) {
            populatedFolders[idx] = folder
        }
        return folder
    }

    var stubbedDeleteFolderError: Error?

    func deleteFolder(id: String) async throws {
        if let error = stubbedDeleteFolderError { throw error }
        populatedFolders.removeAll { $0.id == id }
    }

    func moveItemToFolder(itemId: String, folderId: String?) async throws {}
    func moveItemsToFolder(itemIds: [String], folderId: String?) async throws {}

    // MARK: - Collection CRUD stubbing

    var stubbedCreateCollectionResult: OrgCollection?
    var stubbedCreateCollectionError: Error?
    private(set) var createCollectionCallCount: Int = 0
    private(set) var lastCreateCollectionName: String?
    private(set) var lastCreateCollectionOrgId: String?

    func createCollection(name: String, organizationId: String) async throws -> OrgCollection {
        createCollectionCallCount += 1
        lastCreateCollectionName  = name
        lastCreateCollectionOrgId = organizationId
        if let err = stubbedCreateCollectionError { throw err }
        if let result = stubbedCreateCollectionResult { return result }
        let col = OrgCollection(id: UUID().uuidString, organizationId: organizationId, name: name)
        populatedCollections.append(col)
        return col
    }

    var stubbedRenameCollectionResult: OrgCollection?
    var stubbedRenameCollectionError: Error?
    private(set) var renameCollectionCallCount: Int = 0

    func renameCollection(id: String, organizationId: String, name: String) async throws -> OrgCollection {
        renameCollectionCallCount += 1
        if let err = stubbedRenameCollectionError { throw err }
        let col = stubbedRenameCollectionResult
            ?? OrgCollection(id: id, organizationId: organizationId, name: name)
        if let idx = populatedCollections.firstIndex(where: { $0.id == id }) {
            populatedCollections[idx] = col
        }
        return col
    }

    var stubbedDeleteCollectionError: Error?
    private(set) var deleteCollectionCallCount: Int = 0
    private(set) var lastDeleteCollectionId: String?
    private(set) var lastDeleteCollectionOrgId: String?

    func deleteCollection(id: String, organizationId: String) async throws {
        deleteCollectionCallCount += 1
        lastDeleteCollectionId    = id
        lastDeleteCollectionOrgId = organizationId
        if let err = stubbedDeleteCollectionError { throw err }
        populatedCollections.removeAll { $0.id == id }
    }

}

// MARK: - ItemContent helper

private extension ItemContent {
    func matchesType(_ type: ItemType) -> Bool {
        switch (self, type) {
        case (.login,       .login):      return true
        case (.card,        .card):       return true
        case (.identity,    .identity):   return true
        case (.secureNote,  .secureNote): return true
        case (.sshKey,      .sshKey):     return true
        default:                          return false
        }
    }
}
