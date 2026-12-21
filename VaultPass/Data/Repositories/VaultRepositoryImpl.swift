import Foundation
import CryptoKit
import os.log

// MARK: - VaultRepositoryImpl

/// In-memory vault store, populated by `SyncRepositoryImpl` after each sync.
///
/// All items are held in a flat `[VaultItem]` array. `populate()` and folder/collection changes
/// rebuild the sidebar and search indexes; an item edit updates only that item's entries
/// (`itemsChanged(_:)`), so reads stay lookups and edits stay cheap on large vaults.
///
/// Thread safety: this type is a Swift `actor`. All mutations and reads execute on the
/// actor's cooperative-thread-pool executor — never on the main thread.
actor VaultRepositoryImpl: VaultRepository {
    // Members the extensions in VaultRepositoryImpl+*.swift use are internal rather than private,
    // because Swift's private stops at the file. They are still implementation details of this
    // actor: callers go through the VaultRepository protocols.

    let logger = Logger(subsystem: "com.vaultpass", category: "VaultRepository")

    // MARK: - Dependencies (write path)

    let apiClient:   any VaultPassAPIClientProtocol
    let crypto:      any VaultPassCryptoService
    // `nonisolated`: CipherMapper is Sendable with no mutable state; marking it nonisolated
    // allows the actor init to be called from @MainActor without an actor hop.
    nonisolated let mapper: CipherMapper
    let orgKeyCache: OrgKeyCache
    let accessState: VaultAccessState?
    let vaultKeyCache: VaultKeyCache
    /// Local field history; nil when the feature is not wired (tests, AutoFill).
    private let itemHistory: ItemHistoryRepositoryImpl?

    // MARK: - Raw stores

    // Every write counts as a local change (`localMutationCount`); a full sync's own write is
    // compared before it happens, so it counts too without harm.
    var items: [VaultItem] = [] { didSet { localMutationCount &+= 1 } }
    var folderStore: [Folder] = [] { didSet { localMutationCount &+= 1 } }
    private(set) var localMutationCount: UInt64 = 0
    var organizationStore: [Organization] = []
    var collectionStore: [OrgCollection] = []
    /// Enabled organization policies of the signed-in account (`replaceOrganizationPolicies`).
    var policyStore: [OrganizationPolicy] = []

    /// Internal sync timestamp; not exposed on the protocol (use `GetLastSyncDateUseCase`).
    var lastSyncedAt: Date? = nil

    // MARK: - Mutation bookkeeping

    /// Items whose server revision is unknown after a committed mutation. A save first retries
    /// the refresh; a sync (populate) or lock clears the set, so nothing stays blocked.
    var staleMutationIds: Set<String> = []
    /// Set when the server answered that it has no Archive; the UI then hides the action.
    /// Per unlock, as the next unlock may be another account or an upgraded server.
    var archiveUnsupported = false
    /// Our own confirmed content writes, keyed by the context they replaced. A second window of
    /// the same save (double click) finds the confirmed revision here instead of conflicting.
    var ownSuccessors: [CipherUpdateContext: VaultItem] = [:]
    /// Draft ID → server ID of items created this session, so a repeated create of the same
    /// draft returns the existing item instead of making a copy.
    var createdDraftIds: [String: String] = [:]
    /// Per-item serialization of writes: a save waits for an attachment refresh or another
    /// save of the same item, then rebases on its confirmed revision.
    /// Owner token of each item being written. Cleared on lock: a stale owner's release is
    /// then a no-op, and its own generation check stops it before any further mutation.
    private var busyItemIds: [String: UInt64] = [:]
    private var itemWaiters: [String: [ItemWaiter]] = [:]
    private var nextLeaseToken: UInt64 = 0
    /// Open `beginBulkChanges()` calls; while non-zero, index rebuilds and notifications wait.
    private var bulkDepth = 0
    private var bulkChanged = false
    private var onItemsChanged: (@Sendable () async -> Void)?

    /// Called once after every successful change to items, folders or collections, never after
    /// a lock. Owners of derived indexes (search, related items) rebuild from here.
    func setOnItemsChanged(_ handler: (@Sendable () async -> Void)?) {
        onItemsChanged = handler
    }

    // MARK: - Read indexes

    /// Sidebar lists and counts: rebuilt on population and folder/collection changes, updated
    /// per item on item edits (see `VaultSelectionIndex`).
    /// Every item list `allItems()` serves comes from here, so a change here is a change of
    /// the items. Folder and collection changes bump the revision too; that only costs a
    /// cache rebuild. Bumped on the actor, in the same step as the change.
    private var selectionIndex = VaultSelectionIndex() {
        didSet { itemsRevision &+= 1 }
    }

    private(set) var itemsRevision: UInt64 = 0

    /// Pre-filtered, sorted item lists keyed by SidebarSelection.
    var _bySelection: [SidebarSelection: [VaultItem]] { selectionIndex.bySelection }

    /// Pre-computed counts keyed by SidebarSelection.
    var _counts: [SidebarSelection: Int] { selectionIndex.counts }

    // MARK: - Init

    // `nonisolated` avoids a Swift 6 strict-concurrency error when this init is called
    // from a `@MainActor` context (e.g. AppContainer): stored properties are initialized
    // before the actor is "live", so the actor executor is not yet involved.
    init(
        apiClient:   any VaultPassAPIClientProtocol,
        crypto:      any VaultPassCryptoService,
        mapper:      CipherMapper = CipherMapper(),
        orgKeyCache: OrgKeyCache = OrgKeyCache(),
        accessState: VaultAccessState? = nil,
        vaultKeyCache: VaultKeyCache = VaultKeyCache(),
        itemHistory: ItemHistoryRepositoryImpl? = nil
    ) {
        self.apiClient         = apiClient
        self.crypto            = crypto
        self.mapper            = mapper
        self.orgKeyCache       = orgKeyCache
        self.accessState = accessState
        self.vaultKeyCache = vaultKeyCache
        self.itemHistory = itemHistory
    }

    // MARK: - Write side (called by SyncRepositoryImpl)

    private(set) var sessionGeneration: UInt64 = 0

    func isReadOnly() async -> Bool {
        guard let accessState else { return false }
        return await accessState.mode != .online
    }

    func populate(items: [VaultItem], folders: [Folder], organizations: [Organization],
                  collections: [OrgCollection], syncedAt: Date, expectedGeneration: UInt64) throws {
        guard expectedGeneration == sessionGeneration else { throw SyncError.sessionChanged }
        populate(items: items, folders: folders, organizations: organizations,
                 collections: collections, syncedAt: syncedAt)
    }

    /// Checked and written in one actor turn: no edit can land between the two.
    func populate(items: [VaultItem], folders: [Folder], organizations: [Organization],
                  collections: [OrgCollection], syncedAt: Date, expectedGeneration: UInt64,
                  expectedMutations: UInt64) async throws {
        guard expectedGeneration == sessionGeneration else { throw SyncError.sessionChanged }
        guard expectedMutations == localMutationCount else { throw SyncError.localChangesDuringSync }
        populate(items: items, folders: folders, organizations: organizations,
                 collections: collections, syncedAt: syncedAt)
    }

    func populate(items: [VaultItem], folders: [Folder], organizations: [Organization],
                  collections: [OrgCollection], syncedAt: Date) {
        // A full sync supersedes every pending refresh and local successor.
        staleMutationIds.removeAll()
        ownSuccessors.removeAll()
        recordSyncedChanges(from: self.items, to: items, collections: collections)
        let sameContext = folderStore == folders && organizationStore == organizations && collectionStore == collections
        self.items             = items
        self.folderStore       = folders
        self.organizationStore = organizations
        self.collectionStore   = collections
        self.lastSyncedAt      = syncedAt
        bulkChanged = false
        buildIndexes(allowDelta: sameContext)
        logger.info("Vault populated: \(items.count) item(s), \(folders.count) folder(s), \(organizations.count) org(s), \(collections.count) collection(s)")
    }

    func organizationPolicies() -> [OrganizationPolicy] { policyStore }

    func replaceOrganizationPolicies(_ policies: [OrganizationPolicy], expectedGeneration: UInt64) throws {
        guard expectedGeneration == sessionGeneration else { throw SyncError.sessionChanged }
        policyStore = policies
        logger.info("Organization policies: \(policies.count, privacy: .public) enabled")
    }

    /// Published to the process-wide matcher (Safari, Quick Access and the item list all match
    /// through `LoginURI.match`), checked against the session like the policies.
    func replaceEquivalentDomains(_ domains: EquivalentDomains, expectedGeneration: UInt64) throws {
        guard expectedGeneration == sessionGeneration else { throw SyncError.sessionChanged }
        URIMatchConfiguration.apply(domains)
    }

    /// The policies that apply to this user, from what this actor holds (no hop).
    var currentEffectivePolicies: EffectivePolicies {
        PolicyEvaluator.effective(policies: policyStore, organizations: organizationStore)
    }

    func clearVault() async {
        // Bumped first, before any suspension: every in-flight write checks it after each await.
        sessionGeneration &+= 1
        // Revision pairs captured before this point carry the old history ticket and are dropped.
        itemHistory?.invalidate()
        invalidateItemLeases()
        ownSuccessors.removeAll()
        staleMutationIds.removeAll()
        archiveUnsupported = false
        createdDraftIds.removeAll()
        bulkDepth = 0
        bulkChanged = false
        items             = []
        folderStore       = []
        organizationStore = []
        collectionStore   = []
        policyStore       = []
        URIMatchConfiguration.reset()
        lastSyncedAt      = nil
        searchCache.removeAll()
        selectionIndex.removeAll()
        searchIndex.removeAll()
        // Decrypted history goes with the decrypted vault.
        await itemHistory?.lock()
        // Organization keys share the vault lifecycle, including sign-out.
        await vaultKeyCache.clear()
        await orgKeyCache.clear()
        logger.info("Vault cleared")
    }

    // MARK: - Bulk changes

    /// `async` on purpose: `VaultRepository` has an `async` no-op default, which an `await`
    /// call would otherwise prefer over a synchronous method, silently skipping the bulk mode.
    func beginBulkChanges() async {
        bulkDepth += 1
    }

    func endBulkChanges() async {
        guard bulkDepth > 0 else { return }
        bulkDepth -= 1
        guard bulkDepth == 0, bulkChanged else { return }
        bulkChanged = false
        let generation = sessionGeneration
        buildIndexes()
        await notifyChanged(generation)
    }

    /// Rebuilds the read indexes now, or once at the end of a bulk change. For folder,
    /// collection and organization changes; item edits use `itemsChanged(_:)`.
    func indexesChanged() {
        if bulkDepth > 0 { bulkChanged = true } else { buildIndexes() }
    }

    /// Item edits: moves only these items between sidebar lists and re-indexes only their
    /// search entries, instead of re-sorting the whole vault on the actor (a 5,000-item vault
    /// would otherwise delay every search keystroke behind each edit).
    func itemsChanged<IDs: Sequence>(_ ids: IDs) where IDs.Element == String {
        guard bulkDepth == 0 else {
            bulkChanged = true
            return
        }
        let changes = selectionIndex.apply(changedIDs: ids, in: items)
        searchCache.changed(changes, index: searchIndex)
        for change in changes {
            if let item = change.item {
                guard searchIndex.update(item) else { return buildIndexes() }
            } else {
                searchIndex.remove(id: change.id)
            }
        }
    }

    /// Notifies once per successful change; never for a session that has been locked since.
    func notifyChanged(_ generation: UInt64) async {
        guard generation == sessionGeneration else { return }
        if bulkDepth > 0 { bulkChanged = true; return }
        await onItemsChanged?()
    }

    // MARK: - Per-item serialization

    nonisolated struct ItemLease { let id: String; let token: UInt64 }
    private nonisolated struct ItemWaiter { let token: UInt64; let continuation: CheckedContinuation<Bool, Never> }

    /// Waits for exclusive use of one item. FIFO; ownership is handed directly to the next
    /// waiter so no later caller can barge in. Throws `CancellationError` if the task is
    /// cancelled while queued, and `VaultError.vaultLocked` if the vault locked meanwhile.
    /// Every queued continuation is resumed exactly once: by `releaseItem`, `cancelWaiter` or
    /// `clearVault`, whichever first removes it from the queue.
    func acquireItem(_ id: String, generation: UInt64) async throws -> ItemLease {
        try Task.checkCancellation()
        guard generation == sessionGeneration else { throw VaultError.vaultLocked }
        nextLeaseToken &+= 1
        let token = nextLeaseToken
        if busyItemIds[id] == nil {
            busyItemIds[id] = token
        } else {
            let granted = await withTaskCancellationHandler {
                await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                    itemWaiters[id, default: []].append(ItemWaiter(token: token, continuation: continuation))
                }
            } onCancel: {
                Task { await self.cancelWaiter(id: id, token: token) }
            }
            guard granted else {
                try Task.checkCancellation()
                throw VaultError.vaultLocked
            }
        }
        let lease = ItemLease(id: id, token: token)
        do {
            try Task.checkCancellation()
            guard generation == sessionGeneration else { throw VaultError.vaultLocked }
        } catch {
            releaseItem(lease)
            throw error
        }
        return lease
    }

    func releaseItem(_ lease: ItemLease) {
        // A lock since acquisition invalidated this lease; the item may already be someone else's.
        guard busyItemIds[lease.id] == lease.token else { return }
        guard var waiters = itemWaiters[lease.id], !waiters.isEmpty else {
            busyItemIds[lease.id] = nil
            return
        }
        let next = waiters.removeFirst()
        itemWaiters[lease.id] = waiters.isEmpty ? nil : waiters
        busyItemIds[lease.id] = next.token
        next.continuation.resume(returning: true)
    }

    private func cancelWaiter(id: String, token: UInt64) {
        guard var waiters = itemWaiters[id], let index = waiters.firstIndex(where: { $0.token == token }) else { return }
        let waiter = waiters.remove(at: index)
        itemWaiters[id] = waiters.isEmpty ? nil : waiters
        waiter.continuation.resume(returning: false)
    }

    /// Lock: every queued writer gives up with `vaultLocked`, and no item stays busy into the
    /// next session.
    private func invalidateItemLeases() {
        let waiting = itemWaiters.values.flatMap { $0 }
        itemWaiters.removeAll()
        busyItemIds.removeAll()
        for waiter in waiting { waiter.continuation.resume(returning: false) }
    }

    // MARK: - Mutation helpers

    /// Called right before each write is encrypted and sent, so a cancelled task sends nothing.
    func currentVaultKeys() async throws -> CryptoKeys {
        try Task.checkCancellation()
        do {
            return try await crypto.currentKeys()
        } catch VaultPassCryptoServiceError.vaultLocked {
            throw VaultError.vaultLocked
        }
    }

    func encryptionKeys(for organizationId: String?, vaultKeys: CryptoKeys,
                                orgKeys: [String: CryptoKeys]) throws -> CryptoKeys {
        guard let organizationId else { return vaultKeys }
        guard let orgKey = orgKeys[organizationId] else {
            throw VaultError.organizationKeyUnavailable(organizationId)
        }
        return orgKey
    }

    /// Publishes an item's effective key unless the session ended. A sync that republished the
    /// key cache meanwhile is not an error: the key is written into the current generation.
    /// A lock clears the cache after bumping `sessionGeneration`, so no key survives a lock.
    func publishKey(_ key: Data, for id: String, generation: UInt64) async throws {
        let keyGeneration = await vaultKeyCache.generation
        guard generation == sessionGeneration else { throw VaultError.vaultLocked }
        try await vaultKeyCache.replaceKey(key, for: id, expectedGeneration: keyGeneration)
        guard generation == sessionGeneration else { throw VaultError.vaultLocked }
    }

    func dropKey(for id: String, generation: UInt64) async {
        let keyGeneration = await vaultKeyCache.generation
        guard generation == sessionGeneration else { return }
        await vaultKeyCache.removeKey(for: id, expectedGeneration: keyGeneration)
    }

    /// Stores a server-confirmed copy. Some servers omit `collectionIds` on single-cipher
    /// responses; the local membership is then the one just written.
    func storeLocal(_ item: VaultItem, changedBy source: ItemFieldChange.Source = .thisMac) {
        if let index = items.firstIndex(where: { $0.id == item.id }) {
            let previous = items[index]
            let keep = item.collectionIds.isEmpty && item.organizationId != nil
            items[index] = keep ? item.with(collectionIds: previous.collectionIds) : item
            if previous.revisionDate != item.revisionDate {
                recordHistory([ItemRevisionPair(old: previous, new: items[index])], source: source)
            }
        } else {
            items.append(item)
        }
    }

    // MARK: - Item history

    /// Hands changed revisions to the history store without waiting: history is best effort
    /// and must never delay or fail a save. Field comparison runs on the history actor, in
    /// the order enqueued. The ticket is taken now, while these pairs belong to the current
    /// session; a lock or sign-out before they are written makes the history drop them.
    func recordHistory(_ pairs: [ItemRevisionPair], source: ItemFieldChange.Source,
                               removedItemIDs: [String] = []) {
        guard let itemHistory, !pairs.isEmpty || !removedItemIDs.isEmpty else { return }
        itemHistory.enqueue(pairs, source: source, collections: collectionStore, removedItemIDs: removedItemIDs,
                            ticket: itemHistory.ticket())
    }

    /// Compares only items whose revision changed, so a 5,000-item sync costs one dictionary
    /// pass here; items that disappeared have their history forgotten.
    private func recordSyncedChanges(from old: [VaultItem], to new: [VaultItem], collections: [OrgCollection]) {
        guard let itemHistory, !old.isEmpty else { return }
        var previous = Dictionary(old.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var pairs: [ItemRevisionPair] = []
        let recording = itemHistory.recordingEnabled()
        for item in new {
            guard let before = previous.removeValue(forKey: item.id) else { continue }
            if recording, before.revisionDate != item.revisionDate { pairs.append(ItemRevisionPair(old: before, new: item)) }
        }
        let removed = Array(previous.keys)
        guard !pairs.isEmpty || !removed.isEmpty else { return }
        itemHistory.enqueue(pairs, source: .otherDevice, collections: collections, removedItemIDs: removed,
                            ticket: itemHistory.ticket())
    }

    func requireEditable(_ id: String) throws {
        guard let item = items.first(where: { $0.id == id }) else { return }
        guard item.canEdit(in: collectionStore) else { throw VaultError.readOnlyItem }
    }

    func requireWritableCollections(_ ids: [String]) throws {
        let chosen = collectionStore.filter { ids.contains($0.id) }
        guard !chosen.contains(where: \.readOnly) else { throw VaultError.readOnlyCollection }
    }

    /// Advance only contexts known to have been superseded by our own confirmed writes.
    func rememberSuccessor(from old: CipherUpdateContext?, to item: VaultItem) {
        guard let old else { return }
        let ancestors = ownSuccessors.compactMap { key, value in
            value.content.updateContext == old ? key : nil
        }
        for key in ancestors { ownSuccessors[key] = item }
        ownSuccessors[old] = item
    }

    /// The confirmed copy a draft may be saved on top of without losing anyone's change:
    /// our own write of the same edit (a repeated save), or any copy that differs from the
    /// draft's base only in per-user metadata or attachments (icon upload, favorite, folder).
    func rebaseTarget(for draft: DraftVaultItem) -> VaultItem? {
        guard let context = draft.updateContext, context.state is PreservedCipher else { return nil }
        if let successor = ownSuccessors[context] {
            if sameEncryptedContent(context, successor.content.updateContext)
                || sameEditableContent(draft, successor) { return successor }
            return nil
        }
        if let current = items.first(where: { $0.id == draft.id }),
           current.content.updateContext != context,
           sameEncryptedContent(context, current.content.updateContext) { return current }
        return nil
    }

    /// Keeps the user's edits and any folder/favorite the user changed; takes everything
    /// else, including the optimistic-concurrency revision, from `item`.
    func rebased(_ source: DraftVaultItem, onto item: VaultItem) -> DraftVaultItem {
        let original = (source.updateContext?.state as? PreservedCipher)?.raw
        let folder = source.folderId == original?.folderId ? item.folderId : source.folderId
        let favorite = source.isFavorite == original?.favorite ? item.isFavorite : source.isFavorite
        return DraftVaultItem(id: source.id, folderId: folder, name: source.name,
            isFavorite: favorite, isDeleted: source.isDeleted,
            creationDate: source.creationDate, revisionDate: item.revisionDate,
            content: source.content, reprompt: source.reprompt, organizationId: source.organizationId,
            collectionIds: source.collectionIds, updateContext: item.content.updateContext)
    }

    /// Metadata-only responses may advance an open editor. Content changes from another client
    /// must retain the original optimistic-concurrency token.
    func sameEncryptedContent(_ lhs: CipherUpdateContext?, _ rhs: CipherUpdateContext?) -> Bool {
        guard let a = (lhs?.state as? PreservedCipher)?.raw,
              let b = (rhs?.state as? PreservedCipher)?.raw else { return false }
        func normalized(_ raw: RawCipher) -> NSDictionary? {
            guard let data = try? JSONEncoder().encode(raw),
                  var object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
            for key in ["revisionDate", "deletedDate", "attachments", "folderId", "favorite", "collectionIds"] {
                object.removeValue(forKey: key)
            }
            return object as NSDictionary
        }
        guard let left = normalized(a), let right = normalized(b) else { return false }
        return left == right
    }

    /// True when saving `draft` would write the same plaintext `item` already holds.
    func sameEditableContent(_ draft: DraftVaultItem, _ item: VaultItem) -> Bool {
        let edited = VaultItem(draft)
        return edited.name == item.name && edited.reprompt == item.reprompt
            && edited.organizationId == item.organizationId
            && Set(edited.collectionIds) == Set(item.collectionIds)
            && edited.content.comparable == item.content.comparable
    }

    // MARK: - Index builder

    /// Non-secret search text of every item; concealed values are never stored in it.
    var searchIndex = VaultSearchIndex()
    var searchCache = VaultSearchCache()

    private func buildIndexes(allowDelta: Bool = false) {
        let track = allowDelta && searchCache.count > 0 && searchIndex.integrationsRevision == FieldIntegrations.revision
        let delta = selectionIndex.rebuild(items: items, folders: folderStore, collections: collectionStore,
                                           organizations: organizationStore, trackChanges: track)
        if let delta { searchCache.changed(delta, index: searchIndex) }
        else { searchCache.removeAll() }
        // Re-indexes only items that changed; see `VaultSearchIndex.rebuild`.
        searchIndex.rebuild(items: items, folders: folderStore, collections: collectionStore,
                            organizations: organizationStore)
    }

    // MARK: - Mutation refresh

    /// Reads back one cipher after a committed mutation so the next save carries its revision.
    /// On failure the item stays in `staleMutationIds`; the next save retries and a sync clears it.
    func refreshMutation(id: String) async {
        staleMutationIds.insert(id)
        let generation = sessionGeneration
        do {
            let raw = try await apiClient.fetchCipher(id: id)
            guard generation == sessionGeneration else { return }
            let keys = try await crypto.currentKeys()
            let orgKeys = await orgKeyCache.snapshot()
            guard generation == sessionGeneration else { return }
            let (item, effectiveKey) = try mapper.map(raw: raw, vaultKeys: keys, orgKeys: orgKeys)
            try await publishKey(effectiveKey, for: id, generation: generation)
            if let previous = items.first(where: { $0.id == id })?.content.updateContext,
               sameEncryptedContent(previous, item.content.updateContext) {
                rememberSuccessor(from: previous, to: item)
            }
            storeLocal(item)
            staleMutationIds.remove(id)
            itemsChanged([id])
        } catch { logger.error("Mutation metadata refresh failed; sync required") }
    }

    // MARK: - Private helpers

    /// Collection rights are checked per operation and per collection (see `Organization`);
    /// the server enforces them again, this only refuses before a request that would fail.
    func requireCollectionCreator(_ organizationId: String) throws {
        guard organizationStore.contains(where: { $0.id == organizationId && $0.canCreateCollections }) else {
            throw SharingError.collectionPermissionDenied
        }
    }

    func requireCollectionEditor(_ id: String, organizationId: String) throws {
        guard let org = organizationStore.first(where: { $0.id == organizationId }),
              let collection = collectionStore.first(where: { $0.id == id }), org.canEdit(collection) else {
            throw SharingError.collectionPermissionDenied
        }
    }

    func requireCollectionDeleter(_ id: String, organizationId: String) throws {
        guard let org = organizationStore.first(where: { $0.id == organizationId }),
              let collection = collectionStore.first(where: { $0.id == id }), org.canDelete(collection) else {
            throw SharingError.collectionPermissionDenied
        }
    }

    /// Encrypts a plaintext folder name as a type-2 EncString using the current vault keys.
    ///
    /// - Security: AES-256-CBC + HMAC-SHA256 (Encrypt-then-MAC) with a fresh random IV.
    ///   Same algorithm as cipher field encryption in `CipherMapper.encryptString`.
    func encryptFolderName(_ name: String) async throws -> String {
        let keys: CryptoKeys
        do {
            keys = try await crypto.currentKeys()
        } catch VaultPassCryptoServiceError.vaultLocked {
            throw VaultError.vaultLocked
        }
        guard let data = name.data(using: .utf8) else {
            throw VaultError.decryptionFailed("utf8-encode")
        }
        return try EncString.encrypt(data: data, keys: keys).toString()
    }

    /// Encrypts a plaintext collection name using the organization's symmetric key.
    ///
    /// - Security goal: collection names are org-key-encrypted so any org member
    ///   can read them. The vault key is NOT used — it is per-user, not per-org.
    ///   Algorithm: EncString type-2 (AES-256-CBC + HMAC-SHA256).
    func encryptCollectionName(_ name: String, organizationId: String) async throws -> String {
        _ = try await crypto.currentKeys()
        let orgSnapshot = await orgKeyCache.snapshot()
        guard let orgKey = orgSnapshot[organizationId] else {
            throw VaultError.organizationKeyUnavailable(organizationId)
        }
        guard let data = name.data(using: .utf8) else {
            throw VaultError.decryptionFailed("utf8-encode")
        }
        return try EncString.encrypt(data: data, keys: orgKey).toString()
    }
}

// MARK: - ItemContent search / type matching

nonisolated private extension ItemContent {

    /// Plaintext only: no update context and no source positions, so two copies holding the
    /// same values compare equal however they were produced.
    var comparable: ItemContent {
        var copy = self
        copy.updateContext = nil
        if case .login(let login) = copy {
            copy = .login(LoginContent(username: login.username, password: login.password,
                uris: login.uris.map { LoginURI(uri: $0.uri, matchType: $0.matchType) }, totp: login.totp,
                notes: login.notes, customFields: login.customFields, passkeys: login.passkeys,
                hasUsableOneTimeCode: login.hasUsableOneTimeCode))
        }
        return copy
    }

    func matchesItemType(_ type: ItemType) -> Bool {
        switch (self, type) {
        case (.login,      .login):      return true
        case (.card,       .card):       return true
        case (.identity,   .identity):   return true
        case (.secureNote, .secureNote): return true
        case (.sshKey,     .sshKey):     return true
        default:                         return false
        }
    }
}

nonisolated private extension VaultItem {
}
