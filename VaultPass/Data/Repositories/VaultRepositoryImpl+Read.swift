import Foundation
import os.log

extension VaultRepositoryImpl {
    // MARK: - Read side

    /// The live array includes writes made before a bulk index rebuild.
    func itemsIncludingArchived() async throws -> [VaultItem] {
        items.filter { !$0.isDeleted }
    }

    func allItems() async throws -> [VaultItem] {
        _bySelection[.allItems] ?? []
    }

    /// One actor step: the items and their revision cannot come from different moments.
    func itemsSnapshot() async throws -> VaultItemsSnapshot {
        VaultItemsSnapshot(items: _bySelection[.allItems] ?? [], revision: itemsRevision)
    }

    func folders() async throws -> [Folder] {
        folderStore.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    func organizations() async throws -> [Organization] {
        organizationStore.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    func collections() async throws -> [OrgCollection] {
        collectionStore.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    func items(for collection: String) async throws -> [VaultItem] {
        _bySelection[.collection(collection)] ?? []
    }

    func items(for selection: SidebarSelection) async throws -> [VaultItem] {
        switch selection {
        case .newFolder, .newCollection:
            return []
        default:
            return _bySelection[selection] ?? []
        }
    }

    func searchItems(query: String, in selection: SidebarSelection) async throws -> [VaultItem] {
        try await search(VaultSearchQuery(query), in: selection, includeConcealed: false).items
    }

    func itemCounts() async throws -> [SidebarSelection: Int] {
        _counts
    }

    func itemDetail(id: String) async throws -> VaultItem {
        guard let item = items.first(where: { $0.id == id }) else {
            throw VaultError.itemNotFound(id)
        }
        return item
    }
}

// MARK: - Search

extension VaultRepositoryImpl: VaultSearchRepository {
    /// Takes a snapshot on the actor (copy-on-write, no copying here) and ranks it off the
    /// actor, so a keystroke never waits behind an edit or sync and an edit never waits behind
    /// a search. Cancelling the calling task (a newer keystroke) stops the ranking.
    func search(_ query: VaultSearchQuery, in selection: SidebarSelection,
                includeConcealed: Bool) async throws -> VaultSearchResults {
        try await search(query, in: selection, includeConcealed: includeConcealed, attempt: 0)
    }

    private func search(_ query: VaultSearchQuery, in selection: SidebarSelection,
                        includeConcealed: Bool, attempt: Int) async throws -> VaultSearchResults {
        try Task.checkCancellation()
        let base = _bySelection[selection] ?? []
        guard !query.isEmpty else { return VaultSearchResults(items: base) }
        let revision = FieldIntegrations.revision
        if searchIndex.integrationsRevision != revision {
            searchCache.removeAll()
            searchIndex.rebuild(items: items, folders: folderStore, collections: collectionStore,
                                organizations: organizationStore)
        }
        if !includeConcealed, let hit = searchCache.lookup(query, in: selection, index: searchIndex) { return hit }
        let generation = searchCache.generation
        let results = try await Self.rank(query, in: base, index: searchIndex, collections: collectionStore,
                                          includeConcealed: includeConcealed)
        try Task.checkCancellation()
        guard searchCache.generation == generation, FieldIntegrations.revision == revision else {
            // The vault changed while ranking (a sync, an edit): rank the new snapshot instead of
            // reporting a cancellation the caller reads as "replaced by a newer search", which
            // left the old results on screen.
            guard attempt < 2 else { throw CancellationError() }
            return try await search(query, in: selection, includeConcealed: includeConcealed, attempt: attempt + 1)
        }
        if !includeConcealed {
            searchCache.insert(results, for: query, in: selection, generation: generation)
        }
        return results
    }

    @concurrent
    private static func rank(_ query: VaultSearchQuery, in base: [VaultItem], index: VaultSearchIndex,
                             collections: [OrgCollection], includeConcealed: Bool) async throws -> VaultSearchResults {
        try Task.checkCancellation()
        let hidden = try includeConcealed
            ? VaultConcealedSearch.matches(query, in: base, collections: collections, configuration: index.configuration) : [:]
        return try index.search(query, in: base, concealedMatches: hidden)
    }
}
