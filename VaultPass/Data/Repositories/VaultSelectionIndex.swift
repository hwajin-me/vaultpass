import Foundation

/// Sidebar memberships and counts of the in-memory vault: every selection's items, sorted by
/// name, and how many there are.
///
/// `rebuild` derives everything from scratch (sync, lock-free population, folder or
/// collection changes). `apply` handles item edits: it moves only the changed items between
/// the lists they leave and join, with a binary-search insertion under the same total order
/// as `rebuild`, so a single edit costs O(log n) comparisons plus the array shift instead of
/// a sort of the whole vault. `apply` followed by nothing is always equal to `rebuild` over
/// the same items (see `VaultSelectionIndexTests`).
nonisolated struct VaultSelectionIndex: Sendable {
    private(set) var bySelection: [SidebarSelection: [VaultItem]]
    private(set) var counts: [SidebarSelection: Int]
    /// Organization ID → its collection IDs.
    private(set) var orgCollectionIds: [String: Set<String>] = [:]

    private var folderIds: Set<String> = []
    private var orgIds: Set<String> = []
    private var collectionOrgs: [String: String] = [:]
    private var storedCollectionIds: Set<String> = []
    /// Items as currently indexed, so `apply` knows which lists an item leaves.
    private var indexed: [String: VaultItem] = [:]

    /// Static selections exist with zero counts before the first population, so callers see
    /// 0 rather than nil (e.g. empty-vault tests).
    init() {
        var bySelection: [SidebarSelection: [VaultItem]] = [.allItems: [], .favorites: [], .trash: [], .archive: [], .passkeys: []]
        for type in ItemType.allCases { bySelection[.type(type)] = [] }
        for template in ItemTemplate.allCases { bySelection[.template(template)] = [] }
        self.bySelection = bySelection
        self.counts = bySelection.mapValues(\.count)
    }

    /// Lock and sign-out: nothing at all, not even empty static selections.
    mutating func removeAll() {
        bySelection = [:]
        counts = [:]
        orgCollectionIds = [:]
        folderIds = []
        orgIds = []
        collectionOrgs = [:]
        storedCollectionIds = []
        indexed = [:]
    }

    // MARK: - Order

    /// Name order, case-insensitive and localized as the sidebar shows it; the ID breaks ties
    /// so the order is total and an incremental insertion lands where a full sort puts it.
    static func precedes(_ lhs: VaultItem, _ rhs: VaultItem) -> Bool {
        switch lhs.name.localizedCaseInsensitiveCompare(rhs.name) {
        case .orderedAscending: true
        case .orderedDescending: false
        case .orderedSame: lhs.id < rhs.id
        }
    }

    /// First position whose item does not precede `item`.
    private static func insertionIndex(of item: VaultItem, in list: [VaultItem]) -> Int {
        var low = 0
        var high = list.count
        while low < high {
            let mid = (low + high) / 2
            if precedes(list[mid], item) { low = mid + 1 } else { high = mid }
        }
        return low
    }

    // MARK: - Full rebuild

    @discardableResult
    mutating func rebuild(items: [VaultItem], folders: [Folder], collections: [OrgCollection],
                          organizations: [Organization], trackChanges: Bool = false) -> [(id: String, item: VaultItem?)]? {
        var orgColIds: [String: Set<String>] = [:]
        for collection in collections { orgColIds[collection.organizationId, default: []].insert(collection.id) }
        orgCollectionIds = orgColIds
        folderIds = Set(folders.map(\.id))
        // Organizations come from collections as well, so org filtering works even when the
        // organization list is empty but collections carry their organization ID.
        orgIds = Set(organizations.map(\.id)).union(orgColIds.keys)
        collectionOrgs = Dictionary(collections.map { ($0.id, $0.organizationId) }, uniquingKeysWith: { first, _ in first })
        storedCollectionIds = Set(collections.map(\.id))

        var lists: [SidebarSelection: [VaultItem]] = [.allItems: [], .favorites: [], .trash: [], .archive: [],
                                                     .verificationCodes: [], .passkeys: []]
        for type in ItemType.allCases { lists[.type(type)] = [] }
        for template in ItemTemplate.allCases { lists[.template(template)] = [] }
        for id in folderIds { lists[.folder(id)] = [] }
        for id in storedCollectionIds { lists[.collection(id)] = [] }
        for id in orgIds { lists[.organization(id)] = [] }
        // One sort, one pass: every list is an order-preserving subset.
        for item in items.sorted(by: Self.precedes) {
            for key in memberships(of: item) { lists[key, default: []].append(item) }
        }
        bySelection = lists
        counts = lists.mapValues(\.count)
        let previous = trackChanges ? indexed : [:]
        indexed = Dictionary(items.lazy.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
        guard trackChanges, abs(indexed.count - previous.count) <= 32 else { return nil }
        var delta: [(id: String, item: VaultItem?)] = []
        for (id, item) in indexed where previous[id] != item {
            guard delta.count < 32 else { return nil }
            delta.append((id, item))
        }
        for id in previous.keys where indexed[id] == nil {
            guard delta.count < 32 else { return nil }
            delta.append((id, nil))
        }
        return delta
    }

    // MARK: - Incremental update

    /// Re-indexes the items with these IDs as they now appear in `items` (absent = removed).
    /// Folders, collections and organizations must be unchanged since the last `rebuild`.
    /// Returns the items that actually changed, with nil for removed ones.
    @discardableResult
    mutating func apply<IDs: Sequence>(changedIDs: IDs, in items: [VaultItem]) -> [(id: String, item: VaultItem?)]
        where IDs.Element == String {
        let wanted = Set(changedIDs)
        guard !wanted.isEmpty else { return [] }
        var current: [String: VaultItem] = [:]
        for item in items where wanted.contains(item.id) { current[item.id] = item }
        var changed: [(id: String, item: VaultItem?)] = []
        for id in wanted {
            let old = indexed[id]
            let new = current[id]
            guard old != new else { continue }
            var touched = Set<SidebarSelection>()
            if let old {
                for key in memberships(of: old) {
                    remove(old, from: key)
                    touched.insert(key)
                }
            }
            if let new {
                for key in memberships(of: new) {
                    insert(new, into: key)
                    touched.insert(key)
                }
            }
            for key in touched { refreshCount(of: key) }
            indexed[id] = new
            changed.append((id, new))
        }
        return changed
    }

    private mutating func remove(_ item: VaultItem, from key: SidebarSelection) {
        // Found in a scope of its own: a second reference alive during `remove(at:)` would make
        // copy-on-write copy the whole list on every edit.
        let target: Int? = {
            guard let list = bySelection[key] else { return nil }
            let index = Self.insertionIndex(of: item, in: list)
            if index < list.count, list[index].id == item.id { return index }
            // Only if a name's collation changed underneath (locale change); stays correct.
            return list.firstIndex(where: { $0.id == item.id })
        }()
        if let target { bySelection[key]?.remove(at: target) }
    }

    private mutating func insert(_ item: VaultItem, into key: SidebarSelection) {
        let index = Self.insertionIndex(of: item, in: bySelection[key] ?? [])
        bySelection[key, default: []].insert(item, at: index)
    }

    /// Same keys as `rebuild`: a collection known only from items disappears with its last item.
    private mutating func refreshCount(of key: SidebarSelection) {
        let count = bySelection[key]?.count ?? 0
        if count == 0, case .collection(let id) = key, !storedCollectionIds.contains(id) {
            bySelection[key] = nil
            counts[key] = nil
        } else {
            counts[key] = count
        }
    }

    // MARK: - Membership rules

    /// Every selection that lists `item`. The single source of truth for both paths.
    private func memberships(of item: VaultItem) -> [SidebarSelection] {
        if item.isDeleted { return [.trash] }
        // Archived items live only in Archive: not in All Items, favorites, categories, folders,
        // collections, codes or tags, so search, Quick Access, Watchtower and AutoFill (all fed
        // from those lists or `allItems()`) leave them out, as in 1Password and Bitwarden.
        if item.isArchived { return [.archive] }
        var keys: [SidebarSelection] = [.allItems]
        if item.isFavorite { keys.append(.favorites) }
        // Every non-trashed Login with a non-blank seed. Whether the seed is *usable* is
        // decided at display time, so items with bad seeds still appear (as "unavailable").
        if case .login(let login) = item.content, !login.passkeys.isEmpty { keys.append(.passkeys) }
        if item.hasTOTPSeed { keys.append(.verificationCodes) }
        keys.append(.type(Self.itemType(of: item)))
        if let template = item.template { keys.append(.template(template)) }
        if item.organizationId == nil, let folderId = item.folderId, folderIds.contains(folderId) {
            keys.append(.folder(folderId))
        }
        // Items may reference collections that have not been fetched yet; index those too.
        let collectionIds = Set(item.collectionIds)
        for id in collectionIds { keys.append(.collection(id)) }
        var itemOrgs = Set(collectionIds.compactMap { collectionOrgs[$0] })
        if let id = item.organizationId { itemOrgs.insert(id) }
        for id in itemOrgs where orgIds.contains(id) { keys.append(.organization(id)) }
        return keys
    }

    private static func itemType(of item: VaultItem) -> ItemType {
        switch item.content {
        case .login: .login
        case .card: .card
        case .identity: .identity
        case .secureNote: .secureNote
        case .sshKey: .sshKey
        }
    }
}
