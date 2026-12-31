import Foundation

/// In-memory vault store: write side used by `SyncRepositoryImpl`, read side used by use cases.
/// Implemented by `VaultRepositoryImpl` (a dedicated `actor`) in the Data layer.
/// All methods are `async` — callers must `await` them regardless of their own isolation context.
/// The vault's items with the revision they were read at. Lets a cache keyed by revision
/// (the Safari site index) skip a pass over every item when nothing changed.
struct VaultItemsSnapshot: Sendable {
    let items: [VaultItem]
    let revision: UInt64
}

protocol VaultRepository: AnyObject, Sendable {

    /// False means no change was attempted or the route is unsupported. Errors must not be replayed.
    func tryBulkDelete(ids: [String], permanent: Bool) async throws -> Bool

    /// Invalidates in-flight sync publication on lock/sign-out.
    var sessionGeneration: UInt64 { get async }
    func isReadOnly() async -> Bool
    func populate(items: [VaultItem], folders: [Folder], organizations: [Organization],
                  collections: [OrgCollection], syncedAt: Date, expectedGeneration: UInt64) async throws

    /// Counts every change made to the items or folders on this device. A sync reads it
    /// before downloading and passes it to `populate`, which refuses (`localChangesDuringSync`)
    /// when an edit landed meanwhile.
    var localMutationCount: UInt64 { get async }
    func populate(items: [VaultItem], folders: [Folder], organizations: [Organization],
                  collections: [OrgCollection], syncedAt: Date, expectedGeneration: UInt64,
                  expectedMutations: UInt64) async throws

    /// Vault items neither in Trash nor archived, sorted by name (case-insensitive).
    func allItems() async throws -> [VaultItem]
    func itemsIncludingArchived() async throws -> [VaultItem]

    /// Changes with every change to the items `allItems()` returns (sync, save, delete,
    /// restore, populate, lock). Equal revisions mean equal items within one process.
    var itemsRevision: UInt64 { get async }

    /// `allItems()` and the revision it belongs to, read together.
    func itemsSnapshot() async throws -> VaultItemsSnapshot

    /// Items matching the given sidebar selection, sorted alphabetically.
    func items(for selection: SidebarSelection) async throws -> [VaultItem]

    /// Case-insensitive substring search scoped to the active sidebar selection.
    /// Searches type-specific fields per FR-012:
    /// - Login:      name, username, URIs
    /// - Card:       name, cardholderName
    /// - Identity:   name, email, company
    /// - SecureNote: name
    /// - SSHKey:     name
    func searchItems(query: String, in selection: SidebarSelection) async throws -> [VaultItem]

    /// Cached item counts keyed by `SidebarSelection`. O(1) — served from a pre-built index.
    func itemCounts() async throws -> [SidebarSelection: Int]

    /// Returns the fully-decrypted detail for a single item.
    /// Not cached — re-decrypts on every call (decrypt on demand, per spec).
    func itemDetail(id: String) async throws -> VaultItem

    /// Replaces the in-memory vault store and rebuilds all read indexes.
    /// Called by `SyncRepositoryImpl` after a successful sync.
    func populate(items: [VaultItem], folders: [Folder], organizations: [Organization],
                  collections: [OrgCollection], syncedAt: Date) async

    /// All organizations the user belongs to, sorted alphabetically by name.
    func organizations() async throws -> [Organization]

    /// All collections across all organizations, sorted alphabetically by name.
    func collections() async throws -> [OrgCollection]

    /// Enabled policies of this account's organizations from the last sync (before role
    /// exemptions; see `effectivePolicies()`). Empty when locked or signed out.
    func organizationPolicies() async -> [OrganizationPolicy]

    /// Replaces the stored policies after a sync. Refused when the session changed meanwhile,
    /// so one account's policies never reach another account's vault.
    func replaceOrganizationPolicies(_ policies: [OrganizationPolicy], expectedGeneration: UInt64) async throws

    /// Replaces the account's equivalent domains after a sync, for base-domain URI matching.
    /// Refused like the policies when the session changed meanwhile; cleared on lock.
    func replaceEquivalentDomains(_ domains: EquivalentDomains, expectedGeneration: UInt64) async throws

    /// Items assigned to the given collection, sorted alphabetically by name.
    func items(for collection: String) async throws -> [VaultItem]

    /// Clears the in-memory vault store and all indexes. Called on lock and sign-out.
    func clearVault() async

    /// All folders, sorted alphabetically by name (case-insensitive).
    func folders() async throws -> [Folder]

    /// Re-encrypts `draft`, calls `PUT /ciphers/{id}`, updates the in-memory cache, and
    /// returns the server-confirmed `VaultItem` decoded from the API response.
    func update(_ draft: DraftVaultItem) async throws -> VaultItem

    /// Soft-deletes the item with `id` by calling `PUT /ciphers/{id}/delete`.
    func deleteItem(id: String) async throws

    /// Like `deleteItem(id:)`, but refuses with `VaultError.revisionConflict` when the item is no longer at
    /// `expectedRevision`. Checked while no other edit of the item can run.
    func deleteItem(id: String, expectedRevision: Date) async throws

    /// Permanently removes the trashed item with `id` by calling `DELETE /ciphers/{id}`.
    func permanentDeleteItem(id: String) async throws

    /// Like `permanentDeleteItem(id:)`, with the revision check of `deleteItem(id:expectedRevision:)`.
    func permanentDeleteItem(id: String, expectedRevision: Date) async throws

    /// Permanently removes an item that could not be decrypted (so it is not in the vault and
    /// cannot go to Trash) by calling `DELETE /ciphers/{id}`. Refuses a readable item.
    func deleteUnreadableItem(id: String) async throws

    /// Restores a trashed item by calling `PUT /ciphers/{id}/restore`.
    func restoreItem(id: String) async throws

    /// Archives (`PUT /ciphers/{id}/archive`) or unarchives an item on the server. Throws
    /// `VaultError.archiveUnsupported` when the server has no Archive; nothing changes locally then.
    func setArchived(_ archived: Bool, id: String) async throws

    /// False once this server answered that it has no Archive (until the vault locks).
    func isArchiveSupported() async -> Bool

    /// Encrypts a new `draft`, calls `POST /api/ciphers`, inserts the server-confirmed item
    /// into the in-memory cache, and returns it.
    func create(_ draft: DraftVaultItem) async throws -> VaultItem

    /// Replaces the `attachments` array for the vault item identified by `cipherId`,
    /// patching the in-memory cache without a full re-sync.
    func updateAttachments(_ attachments: [Attachment], for cipherId: String) async

    // MARK: - Folder CRUD

    func createFolder(name: String) async throws -> Folder
    func renameFolder(id: String, name: String) async throws -> Folder
    func deleteFolder(id: String) async throws

    // MARK: - Move to folder

    func moveItemToFolder(itemId: String, folderId: String?) async throws
    func moveItemsToFolder(itemIds: [String], folderId: String?) async throws

    /// Moves a personal item to an organization without losing preserved wire fields.
    func shareItem(id: String, organizationId: String, collectionIds: [String]) async throws -> VaultItem

    // MARK: - Collection CRUD

    func createCollection(name: String, organizationId: String) async throws -> OrgCollection
    func renameCollection(id: String, organizationId: String, name: String) async throws -> OrgCollection
    func deleteCollection(id: String, organizationId: String) async throws

    // MARK: - Bulk changes

    /// Defers index rebuilds and change notifications until the matching `endBulkChanges()`,
    /// so importing thousands of items rebuilds the lists once instead of once per item.
    /// Calls nest; a lock ends every open bulk change.
    func beginBulkChanges() async
    func endBulkChanges() async
}

extension VaultRepository {
    func tryBulkDelete(ids: [String], permanent: Bool) async throws -> Bool { false }
}

extension VaultRepository {
    /// Test doubles never change while a sync runs.
    var localMutationCount: UInt64 { get async { 0 } }
    func populate(items: [VaultItem], folders: [Folder], organizations: [Organization],
                  collections: [OrgCollection], syncedAt: Date, expectedGeneration: UInt64,
                  expectedMutations: UInt64) async throws {
        try await populate(items: items, folders: folders, organizations: organizations,
                           collections: collections, syncedAt: syncedAt, expectedGeneration: expectedGeneration)
    }

    /// Test doubles and fixtures have no unreadable items.
    func deleteUnreadableItem(id: String) async throws { throw VaultError.readOnlyItem }
    func beginBulkChanges() async {}
    func endBulkChanges() async {}

    // Defaults for stores without organization support (test doubles, AutoFill): no policies.
    func organizationPolicies() async -> [OrganizationPolicy] { [] }
    func replaceOrganizationPolicies(_ policies: [OrganizationPolicy], expectedGeneration: UInt64) async throws {}
    func replaceEquivalentDomains(_ domains: EquivalentDomains, expectedGeneration: UInt64) async throws {}

    /// The policies that apply to this user, with role exemptions applied.
    func effectivePolicies() async throws -> EffectivePolicies {
        PolicyEvaluator.effective(policies: await organizationPolicies(), organizations: try await organizations())
    }
}

// MARK: - Errors

nonisolated enum VaultError: Error, LocalizedError {
    case organizationKeyUnavailable(String)
    case revisionConflict
    case vaultLocked
    case decryptionFailed(String)
    case itemNotFound(String)
    /// Every collection that holds the item is read-only for this user.
    case readOnlyItem
    /// A chosen destination collection is read-only for this user.
    case readOnlyCollection
    /// Permanent deletion of an item that is not (or no longer) in Trash, for example one
    /// restored by a sync while a batch was running. Only trashed items are ever deleted for good.
    case notInTrash
    /// An organization policy forbids this change; the message says which and what to do.
    case policyForbids(String)
    /// The server has no cipher Archive (for example Vaultwarden). Never emulated locally:
    /// a local-only flag would not reach other devices.
    case archiveUnsupported
    /// The server no longer has the item (deleted elsewhere, or access removed).
    case itemNoLongerExists

    var errorDescription: String? {
        switch self {
        case .organizationKeyUnavailable:
            return "The organization key is unavailable. Sync your vault before making changes."
        case .revisionConflict:
            return "This item changed on the server. Sync your vault before saving again."
        case .vaultLocked:
            return "The vault is locked. Please unlock to continue."
        case .decryptionFailed(let detail):
            return "Decryption failed: \(detail)"
        case .itemNotFound(let id):
            return "Item not found: \(id)"
        case .readOnlyItem:
            return "You can view this item but not change it. Its collections are read-only for you."
        case .readOnlyCollection:
            return "You can't add items to a read-only collection. Choose a collection you can edit."
        case .notInTrash:
            return "This item is no longer in Trash, so it was not deleted."
        case .policyForbids(let message):
            return message
        case .archiveUnsupported:
            return "This server doesn't support Archive."
        case .itemNoLongerExists:
            return "This item no longer exists."
        }
    }
}

extension VaultRepository {
    /// Every item outside Trash, archived ones included. Exports, duplicate checks and sync
    /// bookkeeping use this so archived items are never lost; lists, search, Watchtower, Quick
    /// Access and AutoFill use `allItems()`, which leaves them out.
    func itemsIncludingArchived() async throws -> [VaultItem] {
        let active = try await allItems()
        let activeIDs = Set(active.map(\.id))
        // De-duplicated so a store that lists archived items in both never doubles them.
        return active + (try await items(for: .archive)).filter { !activeIDs.contains($0.id) }
    }
}

extension VaultRepository {
    func deleteItem(id: String, expectedRevision: Date) async throws {
        guard try await itemDetail(id: id).revisionDate == expectedRevision else { throw VaultError.revisionConflict }
        try await deleteItem(id: id)
    }

    func permanentDeleteItem(id: String, expectedRevision: Date) async throws {
        guard try await itemDetail(id: id).revisionDate == expectedRevision else { throw VaultError.revisionConflict }
        try await permanentDeleteItem(id: id)
    }
}
